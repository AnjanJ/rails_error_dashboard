# frozen_string_literal: true

require "rails_helper"

# hardening-1-0-rc2/REQ-95. A row that stands for a whole error type shows the
# message of, and links to, the type's most recently seen group. The User
# Impact page and the digest each asked for that group once per type.
RSpec.describe RailsErrorDashboard::Queries::LatestGroupByType do
  let(:scope) { RailsErrorDashboard::ErrorLog.all }

  around { |example| travel_to(Time.utc(2026, 11, 3, 17, 0, 0)) { example.run } }

  def group(error_type, seen, **attributes)
    create(:error_log, { error_type: error_type, occurred_at: seen - 1.hour, last_seen_at: seen }.merge(attributes))
  end

  # The query each caller ran once per type.
  def picked_one_at_a_time(relation, error_type)
    relation.where(error_type: error_type)
            .order(Arel.sql("COALESCE(last_seen_at, occurred_at) DESC"), id: :desc).first
  end

  it "gives each type its most recently seen group, whatever order they were stored in" do
    group("A", 3.days.ago)
    latest_a = group("A", 1.day.ago, message: "the latest A")
    group("A", 2.days.ago)
    latest_b = group("B", 5.hours.ago)
    group("B", 6.hours.ago)
    group("C", 1.minute.ago)

    latest = described_class.call(scope, %w[A B])

    expect(latest.keys).to match_array(%w[A B])
    expect(latest["A"]).to have_attributes(id: latest_a.id, error_type: "A", message: "the latest A", last_seen_at: 1.day.ago)
    expect(latest["B"].id).to eq(latest_b.id)
  end

  it "takes the group stored last when two of a type were seen at the same instant" do
    group("A", 1.day.ago)
    second = group("A", 1.day.ago)

    expect(described_class.call(scope, %w[A])["A"].id).to eq(second.id)
  end

  it "reads a group from before last_seen_at existed by its first sighting" do
    group("A", 2.days.ago)
    legacy = create(:error_log, error_type: "A", occurred_at: 1.day.ago)
    legacy.update_columns(last_seen_at: nil)

    latest = described_class.call(scope, %w[A])["A"]

    expect(latest.id).to eq(legacy.id)
    expect(latest.last_seen_at).to be_nil
    expect(latest.occurred_at).to eq(1.day.ago)
  end

  it "looks only inside the scope it is given" do
    mine = create(:application)
    in_scope = group("A", 3.days.ago, application: mine, user_id: 7)
    group("A", 2.days.ago, application: mine, user_id: nil)
    group("A", 1.day.ago, user_id: 7)
    # Outside the scope, seen at the very instant of the group inside it, and stored later.
    group("A", 3.days.ago, user_id: 7)

    narrowed = RailsErrorDashboard::ErrorLog.where(application_id: mine.id).where.not(user_id: nil)

    expect(described_class.call(narrowed, %w[A])["A"].id).to eq(in_scope.id)
  end

  it "picks, for every type, the group the one-type-at-a-time query picked" do
    DashboardSeed.new.grow_to(4)
    relation = scope.where.not(user_id: nil)
    types = relation.distinct.pluck(:error_type)

    latest = described_class.call(relation, types)

    expect(types.size).to be > 4
    expect(latest.transform_values(&:id)).to eq(types.index_with { |error_type| picked_one_at_a_time(relation, error_type).id })
  end

  it "runs one statement however many types it is asked for, and none for no types" do
    DashboardSeed.new.grow_to(4)
    types = scope.distinct.pluck(:error_type)

    two = QueryGrowth.measure { described_class.call(scope, types.first(2)) }
    all = QueryGrowth.measure { described_class.call(scope, types) }
    none = QueryGrowth.measure { expect(described_class.call(scope, [])).to eq({}) }

    expect([ two.count, all.count, none.count ]).to eq([ 1, 1, 0 ])
    expect(QueryGrowth.difference(two, all)).to eq([])
  end

  it "loads the columns a row shows, not the backtrace" do
    group("A", 1.day.ago)

    expect(described_class.call(scope, %w[A])["A"].attributes.keys)
      .to match_array(%w[id error_type message last_seen_at occurred_at])
  end
end
