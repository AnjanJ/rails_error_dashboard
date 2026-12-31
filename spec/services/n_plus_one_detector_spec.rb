# frozen_string_literal: true

require "rails_helper"

RSpec.describe RailsErrorDashboard::Services::NplusOneDetector do
  describe ".call" do
    it "returns empty array for nil breadcrumbs" do
      expect(described_class.call(nil)).to eq([])
    end

    it "returns empty array for empty breadcrumbs" do
      expect(described_class.call([])).to eq([])
    end

    it "returns empty array when no SQL breadcrumbs" do
      breadcrumbs = [
        { "c" => "controller", "m" => "UsersController#index" },
        { "c" => "cache", "m" => "cache read: users/1" }
      ]
      expect(described_class.call(breadcrumbs)).to eq([])
    end

    it "does NOT flag queries below default threshold (3)" do
      breadcrumbs = [
        { "c" => "sql", "m" => "SELECT * FROM users WHERE id = 1", "d" => 1.0 },
        { "c" => "sql", "m" => "SELECT * FROM users WHERE id = 2", "d" => 1.5 }
      ]
      expect(described_class.call(breadcrumbs)).to eq([])
    end

    it "detects N+1 when same query pattern repeated 3+ times" do
      breadcrumbs = [
        { "c" => "sql", "m" => "SELECT * FROM users WHERE id = 1", "d" => 1.0 },
        { "c" => "sql", "m" => "SELECT * FROM users WHERE id = 2", "d" => 1.5 },
        { "c" => "sql", "m" => "SELECT * FROM users WHERE id = 3", "d" => 0.8 }
      ]
      results = described_class.call(breadcrumbs)
      expect(results.size).to eq(1)
      expect(results.first[:count]).to eq(3)
      expect(results.first[:fingerprint]).to include("SELECT * FROM users WHERE id = ?")
      expect(results.first[:total_duration_ms]).to be_within(0.01).of(3.3)
      expect(results.first[:sample_query]).to be_a(String)
    end

    it "normalizes numeric literals" do
      breadcrumbs = [
        { "c" => "sql", "m" => "SELECT * FROM posts WHERE id = 42", "d" => 1.0 },
        { "c" => "sql", "m" => "SELECT * FROM posts WHERE id = 99", "d" => 1.0 },
        { "c" => "sql", "m" => "SELECT * FROM posts WHERE id = 7", "d" => 1.0 }
      ]
      results = described_class.call(breadcrumbs)
      expect(results.size).to eq(1)
    end

    it "normalizes string literals" do
      breadcrumbs = [
        { "c" => "sql", "m" => "SELECT * FROM users WHERE name = 'Alice'", "d" => 1.0 },
        { "c" => "sql", "m" => "SELECT * FROM users WHERE name = 'Bob'", "d" => 1.0 },
        { "c" => "sql", "m" => "SELECT * FROM users WHERE name = 'Carol'", "d" => 1.0 }
      ]
      results = described_class.call(breadcrumbs)
      expect(results.size).to eq(1)
      expect(results.first[:fingerprint]).to include("name = ?")
    end

    it "normalizes IN clauses" do
      breadcrumbs = [
        { "c" => "sql", "m" => "SELECT * FROM posts WHERE id IN (1, 2, 3)", "d" => 1.0 },
        { "c" => "sql", "m" => "SELECT * FROM posts WHERE id IN (4, 5)", "d" => 1.0 },
        { "c" => "sql", "m" => "SELECT * FROM posts WHERE id IN (6, 7, 8, 9)", "d" => 1.0 }
      ]
      results = described_class.call(breadcrumbs)
      expect(results.size).to eq(1)
      expect(results.first[:fingerprint]).to include("IN (?)")
    end

    it "does NOT strip double-quoted PostgreSQL identifiers" do
      breadcrumbs = [
        { "c" => "sql", "m" => 'SELECT "posts"."user_id" FROM "posts" WHERE "posts"."id" = 1', "d" => 1.0 },
        { "c" => "sql", "m" => 'SELECT "posts"."user_id" FROM "posts" WHERE "posts"."id" = 2', "d" => 1.0 },
        { "c" => "sql", "m" => 'SELECT "posts"."user_id" FROM "posts" WHERE "posts"."id" = 3', "d" => 1.0 }
      ]
      results = described_class.call(breadcrumbs)
      expect(results.size).to eq(1)
      expect(results.first[:fingerprint]).to include('"posts"')
    end

    it "returns results with expected structure" do
      breadcrumbs = [
        { "c" => "sql", "m" => "SELECT * FROM users WHERE id = 1", "d" => 1.0 },
        { "c" => "sql", "m" => "SELECT * FROM users WHERE id = 2", "d" => 2.0 },
        { "c" => "sql", "m" => "SELECT * FROM users WHERE id = 3", "d" => 3.0 }
      ]
      result = described_class.call(breadcrumbs).first
      expect(result).to have_key(:fingerprint)
      expect(result).to have_key(:count)
      expect(result).to have_key(:total_duration_ms)
      expect(result).to have_key(:sample_query)
    end

    it "detects multiple N+1 patterns and sorts by count desc" do
      breadcrumbs = [
        { "c" => "sql", "m" => "SELECT * FROM users WHERE id = 1", "d" => 1.0 },
        { "c" => "sql", "m" => "SELECT * FROM users WHERE id = 2", "d" => 1.0 },
        { "c" => "sql", "m" => "SELECT * FROM users WHERE id = 3", "d" => 1.0 },
        { "c" => "sql", "m" => "SELECT * FROM comments WHERE post_id = 1", "d" => 0.5 },
        { "c" => "sql", "m" => "SELECT * FROM comments WHERE post_id = 2", "d" => 0.5 },
        { "c" => "sql", "m" => "SELECT * FROM comments WHERE post_id = 3", "d" => 0.5 },
        { "c" => "sql", "m" => "SELECT * FROM comments WHERE post_id = 4", "d" => 0.5 },
        { "c" => "sql", "m" => "SELECT * FROM comments WHERE post_id = 5", "d" => 0.5 }
      ]
      results = described_class.call(breadcrumbs)
      expect(results.size).to eq(2)
      expect(results.first[:count]).to be >= results.last[:count]
    end

    it "respects configurable threshold parameter" do
      breadcrumbs = [
        { "c" => "sql", "m" => "SELECT * FROM users WHERE id = 1", "d" => 1.0 },
        { "c" => "sql", "m" => "SELECT * FROM users WHERE id = 2", "d" => 1.0 }
      ]
      # Default threshold 3 — not detected
      expect(described_class.call(breadcrumbs)).to eq([])
      # Custom threshold 2 — detected
      results = described_class.call(breadcrumbs, threshold: 2)
      expect(results.size).to eq(1)
    end

    it "never raises (rescue => [])" do
      # Pass something weird that would cause errors
      expect(described_class.call("not an array")).to eq([])
      expect(described_class.call(123)).to eq([])
    end
  end

  describe ".normalize_sql" do
    it "replaces numeric literals with ?" do
      expect(described_class.normalize_sql("WHERE id = 42")).to eq("WHERE id = ?")
    end

    it "replaces string literals with ?" do
      expect(described_class.normalize_sql("WHERE name = 'Alice'")).to eq("WHERE name = ?")
    end

    it "replaces IN lists with ?" do
      expect(described_class.normalize_sql("WHERE id IN (1, 2, 3)")).to eq("WHERE id IN (?)")
    end

    it "preserves double-quoted identifiers" do
      sql = '"posts"."user_id"'
      expect(described_class.normalize_sql(sql)).to eq('"posts"."user_id"')
    end

    it "handles combined patterns" do
      sql = "SELECT * FROM users WHERE id = 42 AND name = 'Bob' AND status IN (1, 2)"
      normalized = described_class.normalize_sql(sql)
      expect(normalized).to eq("SELECT * FROM users WHERE id = ? AND name = ? AND status IN (?)")
    end
  end

  # hardening-1-0-rc2/REQ-118. N+1 Queries normalizes every sql crumb of every
  # error in its window, and the same statements come back in error after error.
  describe "the statements remembered for one page load" do
    let(:memo) { described_class::Fingerprints.new }

    statements = [
      "SELECT 1",
      %(SELECT "users".* FROM "users" WHERE "users"."id" = 42 LIMIT 1),
      %(SELECT "users".* FROM "users" WHERE "users"."id" = 43 LIMIT 1),
      %(SELECT "users".* FROM "users" WHERE "users"."id" = $1 LIMIT $2),
      "SELECT * FROM users WHERE name = 'Alice' AND note = 'it''s 5'",
      "SELECT * FROM users WHERE id IN (1, 2, 3)",
      "SELECT * FROM users WHERE id in (4,5) AND state IN ('open', 'new')",
      "SELECT * FROM orders WHERE total > 10.5 AND qty = -3",
      %(SELECT "t1"."col2" FROM "2024_sales" AS t1 WHERE t1.x = 7),
      "SELECT * FROM users WHERE name = 'cut off at the li",
      "INSERT INTO caf\u00e9s (name) VALUES ('caf\u00e9 9')",
      "ROLLBACK",
      "bytes \xFF = 12"
    ]

    it "are fingerprinted as normalize_sql does, the first time and the next" do
      2.times do
        statements.each { |sql| expect(memo[sql]).to eq(described_class.normalize_sql(sql)) }
      end
    end

    it "give the same patterns as without it" do
      crumbs = (statements * 3).each_with_index.map { |sql, index| { "c" => "sql", "m" => sql, "d" => index } }
      expected = described_class.call(crumbs)

      expect(expected).to include(a_hash_including(fingerprint: "SELECT * FROM users WHERE id IN (?)", count: 3))
      expect(described_class.call(crumbs, fingerprints: memo)).to eq(expected)
      expect(described_class.call(crumbs, fingerprints: memo)).to eq(expected)
    end

    it "are normalized once each" do
      expect(described_class).to receive(:normalize_sql).with("SELECT 1").once.and_call_original
      expect(described_class).to receive(:normalize_sql).with("SELECT 2").once.and_call_original

      3.times { [ "SELECT 1", "SELECT 2" ].each { |sql| memo[sql.dup] } }
    end

    it "are never more than the limit, and one past it is still fingerprinted" do
      stub_const("#{described_class}::Fingerprints::LIMIT", 5)

      sizes = (1..20).map do |id|
        expect(memo["SELECT * FROM users WHERE id = #{id} AND name = 'n#{id}'"]).to eq("SELECT * FROM users WHERE id = ? AND name = ?")
        memo.size
      end

      expect(sizes).to eq([ 1, 2, 3, 4 ] + [ 5 ] * 16)
    end
  end
end
