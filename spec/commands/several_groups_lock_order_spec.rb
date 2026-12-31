# frozen_string_literal: true

require "rails_helper"
require "support/lock_race"

# hardening-1-0-rc2/REQ-110, T108. A storm flush holds a chunk of groups at
# once, by id. Every other writer that takes several groups, or several of
# their event buckets, in one transaction has to take them in the same order,
# or the two can each hold what the other waits for and PostgreSQL kills one.
#
# One UPDATE or DELETE of many rows takes them in the order it scans them. That
# is where they lie in the table whenever PostgreSQL picks a bitmap or a
# sequential scan, not their ids. The examples rewrite rows to put them out of
# order, and have the planner scan the table.
RSpec.describe "Writers of several groups, beside a storm flush", :non_transactional do
  self.use_transactional_tests = false

  let(:logs) { RailsErrorDashboard::ErrorLog }
  let(:buckets) { RailsErrorDashboard::EventCount }
  let(:application) do
    RailsErrorDashboard::Application.find_or_create_by_name(RailsErrorDashboard.resolved_application_name)
  end
  # Opaque identities, in the order of their hashes.
  let(:identities) do
    %w[a b c].map { |name| name * 64 }
             .sort_by { |identity| RailsErrorDashboard::Services::ErrorHashGenerator.complete(identity, application.id) }
  end
  let(:entries) { identities.map { |identity| entry(identity) } }

  before do
    unless logs.connection.adapter_name.downcase == "postgresql"
      skip "PostgreSQL only: the interleaving is read from pg_stat_activity"
    end
    RailsErrorDashboard.reset_configuration!
    allow(RailsErrorDashboard::Services::ErrorBroadcaster).to receive(:available?).and_return(false)
    application
  end

  after { RailsErrorDashboard.reset_configuration! }

  def entry(identity, **changes)
    now = Time.current.iso8601
    {
      "error_class" => "LockOrderError", "message" => "lock order", "first_app_frame" => "app/models/order.rb",
      "controller_name" => "orders", "action_name" => "show", "count" => 5,
      "first_seen_at" => now, "last_seen_at" => now, "opaque_identity" => identity
    }.merge(changes.stringify_keys)
  end

  def flush(given = entries, batch_id: "flush")
    RailsErrorDashboard::Commands::FlushStormCounts.call(entries: given, batch_id: batch_id)
  end

  # The three groups, whose rows lie in the order third, first, second.
  def seeded_groups(**state)
    flush(batch_id: "seed")
    logs.update_all(state) if state.any?
    logs.order(:id).to_a.tap { |first, second, _third| [ first, second ].each { |group| rewrite(group) } }
  end

  # A new version of the row, after the others in the table.
  def rewrite(row) = row.class.where(id: row.id).update_all("updated_at = updated_at")

  # Runs the block, on this thread's connection, without index scans.
  def scanning_the_table
    settings = %w[enable_indexscan enable_bitmapscan]
    settings.each { |name| logs.connection.execute("SET #{name} = off") }
    yield
  ensure
    settings.each { |name| logs.connection.execute("RESET #{name}") }
  end

  describe "deleting groups on the dashboard or by retention" do
    it "deletes groups a flush is counting on, and both finish" do
      groups = seeded_groups
      deleting = -> { scanning_the_table { RailsErrorDashboard::Commands::BatchDeleteErrors.call(groups.map(&:id)) } }

      flushed, deleted = LockRace.behind(groups.second, -> { flush }, deleting)

      expect(flushed).to include(success: true, reconciled: 15, failed: 0)
      expect(deleted).to include(success: true, count: 3, errors: [])
      expect(logs.count).to eq(0)
    end

    it "keeps a group that a flush counted on while retention waited for it" do
      groups = seeded_groups(last_seen_at: 40.days.ago, status: "wont_fix")
      expired = RailsErrorDashboard::RetentionCleanupJob.expired_scope(30.days.ago)
      deleting = -> { scanning_the_table { RailsErrorDashboard::RetentionCleanupJob.delete_with_dependents(expired) } }

      flushed, deleted = LockRace.behind(groups.second, -> { flush }, deleting)

      expect(flushed).to include(success: true, reconciled: 15, failed: 0)
      expect(deleted).to eq(0)
      expect(logs.order(:id).pluck(:id, :occurrence_count)).to eq(groups.map { |group| [ group.id, 10 ] })
    end

    it "deletes the event buckets a flush is adding to, and both finish" do
      groups = seeded_groups
      buckets.order(:id).first(2).each { |bucket| rewrite(bucket) }
      deleting = -> { scanning_the_table { RailsErrorDashboard::Commands::BatchDeleteErrors.call(groups.map(&:id)) } }

      flushed, deleted = LockRace.between(-> { flush }, deleting, pausing_after: /\AUPDATE "#{buckets.table_name}"/)

      expect(flushed).to include(success: true, reconciled: 15, failed: 0)
      expect(deleted).to include(success: true, count: 3, errors: [])
    end
  end

  # Storing a pair has PostgreSQL check both its foreign keys, with a KEY SHARE
  # lock on each group, which a delete of the two refuses.
  describe "cascade detection" do
    let(:patterns) { RailsErrorDashboard::CascadePattern }

    # The parent occurs three times, each child five seconds after it.
    def occurring(parent, *children)
      3.times do |index|
        at = (10 + index * 10).minutes.ago
        create(:error_occurrence, error_log: parent, occurred_at: at)
        children.each { |child| create(:error_occurrence, error_log: child, occurred_at: at + 5.seconds) }
      end
    end

    def pair(parent, child)
      RailsErrorDashboard::Commands::UpsertCascadePattern.call(
        [ { parent_error_id: parent.id, child_error_id: child.id, frequency: 3, parent_occurrences: 3,
            total_delay_seconds: 3.0, counted_from: nil } ], counted_until: 5.minutes.ago
      )
    end

    { "the later group is the parent" => :itself, "the later group is the child" => :reverse }.each do |name, direction|
      it "stores a pair beside a delete of its groups, and both finish, when #{name} (hardening-1-0-rc2/REQ-110)" do
        groups = seeded_groups
        parent, child = [ groups.last, groups.first ].public_send(direction)
        deleting = -> { RailsErrorDashboard::Commands::BatchDeleteErrors.call(groups.map(&:id)) }

        deleted, paired = LockRace.behind(groups.second, deleting, -> { pair(parent, child) })

        expect(deleted).to include(success: true, count: 3, errors: [])
        # It waited for the delete's claim. Then it stored the pair, which went
        # with its groups, or, if the delete was quicker, found the groups gone.
        expect(paired).to include(updated: 0)
        expect(paired[:created]).to be_between(0, 1)
        expect([ logs.count, patterns.count ]).to eq([ 0, 0 ])
      end

      it "stores no pair of groups that go while it waits for them, when #{name} (hardening-1-0-rc2/REQ-110)" do
        groups = seeded_groups
        parent, child = [ groups.last, groups.first ].public_send(direction)
        paired = nil

        # Locked twice: for the claim, and to delete them.
        deleted = LockRace.while_paused(-> { RailsErrorDashboard::Commands::BatchDeleteErrors.call(groups.map(&:id)) },
                                        after: /\ASELECT .*"#{logs.table_name}".* FOR UPDATE/, nth: 2) do
          paired = LockRace.connected { pair(parent, child) }
          LockRace.wait_until("the pair never waited") { LockRace.waiting >= 1 }
        end

        expect(deleted).to include(success: true, count: 3, errors: [])
        expect(LockRace.finish(paired)).to eq(created: 0, updated: 0)
        expect([ logs.count, patterns.count ]).to eq([ 0, 0 ])
      end
    end

    it "has a pattern it stores while a delete waits for its groups deleted with them (hardening-1-0-rc2/REQ-110)" do
      groups = seeded_groups
      occurring(groups.last, groups.first)

      detected, deleted = LockRace.between(
        -> { RailsErrorDashboard::Services::CascadeDetector.call(lookback_hours: 1) },
        -> { RailsErrorDashboard::Commands::BatchDeleteErrors.call(groups.map(&:id)) },
        pausing_after: /\AINSERT INTO "#{patterns.table_name}"/
      )

      expect(detected).to eq(detected: 1, updated: 0)
      expect(deleted).to include(success: true, count: 3, errors: [])
      expect([ logs.count, patterns.count ]).to eq([ 0, 0 ])
    end

    # Detection holds several patterns at once, so both take them by id.
    it "updates the patterns a delete of its groups is deleting, and both finish (hardening-1-0-rc2/REQ-110)" do
      groups = seeded_groups
      first, second, third = groups
      occurring(first, second, third)
      # Their ids run against their pairs, and they lie in the table against their ids.
      known = [ third, second ].map { |child| create(:cascade_pattern, parent_error: first, child_error: child, counted_until: 2.hours.ago) }
      rewrite(known.first)
      deleting = -> { scanning_the_table { RailsErrorDashboard::Commands::BatchDeleteErrors.call(groups.map(&:id)) } }

      detected, deleted = LockRace.between(
        -> { RailsErrorDashboard::Services::CascadeDetector.call(lookback_hours: 1) }, deleting,
        pausing_after: /\AINSERT INTO "#{patterns.table_name}"/
      )

      expect(detected).to eq(detected: 0, updated: 2)
      expect(deleted).to include(success: true, count: 3, errors: [])
      expect([ logs.count, patterns.count ]).to eq([ 0, 0 ])
    end

    # A chunk is one statement, which takes its patterns in the order it lists them.
    it "takes the patterns of a chunk in the order a delete of their groups does (hardening-1-0-rc2/REQ-110)" do
      groups = seeded_groups
      first, second, third = groups
      3.times do |index|
        at = (10 + index * 10).minutes.ago
        groups.each_with_index { |group, place| create(:error_occurrence, error_log: group, occurred_at: at + (place * 5).seconds) }
      end
      # Their ids run against their pairs.
      known = [ [ second, third ], [ first, third ], [ first, second ] ].map do |parent, child|
        create(:cascade_pattern, parent_error: parent, child_error: child, counted_until: 2.hours.ago)
      end

      detected, deleted = LockRace.behind(
        known.second,
        -> { RailsErrorDashboard::Services::CascadeDetector.call(lookback_hours: 1) },
        -> { RailsErrorDashboard::Commands::BatchDeleteErrors.call(groups.map(&:id)) }
      )

      expect(detected).to eq(detected: 0, updated: 3)
      expect(deleted).to include(success: true, count: 3, errors: [])
      expect([ logs.count, patterns.count ]).to eq([ 0, 0 ])
    end

    it "stores each pair once when two runs find it at once (hardening-1-0-rc2/REQ-110)" do
      groups = seeded_groups
      occurring(groups.first, groups.last)
      detecting = -> { RailsErrorDashboard::Services::CascadeDetector.call(lookback_hours: 1) }

      runs = LockRace.between(detecting, detecting, pausing_after: /\AINSERT INTO "#{patterns.table_name}"/)

      # The second waited for the first, and leaves what that one counted.
      expect(runs).to eq([ { detected: 1, updated: 0 }, { detected: 0, updated: 0 } ])
      expect(patterns.pluck(:frequency, :parent_occurrences)).to eq([ [ 3, 3 ] ])
    end
  end

  # hardening-1-0-rc2/REQ-114: detection and retention both delete the hidden
  # cascade patterns, and may do so at once.
  it "deletes the hidden cascade patterns twice at once, and both finish (hardening-1-0-rc2/REQ-110)" do
    groups = seeded_groups
    hidden = groups.each_cons(2).to_a.push([ groups.last, groups.first ]).map do |parent, child|
      create(:cascade_pattern, parent_error: parent, child_error: child, cascade_probability: 0.1, last_detected_at: 31.days.ago)
    end
    hidden.first(2).each { |pattern| rewrite(pattern) }
    deleting = -> { RailsErrorDashboard::Commands::DeleteCascadePatterns.hidden }

    counts = LockRace.behind(hidden.second, deleting, -> { scanning_the_table(&deleting) })

    expect(counts).to eq([ 3, 0 ])
    expect(RailsErrorDashboard::CascadePattern.count).to eq(0)
  end

  # A flush the queue delivered after the events' own retention: both add to
  # the same old buckets.
  it "adds to the buckets that occurrence retention is adding to, and both finish" do
    # Ids against the hashes, the order the flush reaches its entries in.
    entries.reverse_each.with_index { |given, index| flush([ given ], batch_id: "seed-#{index}") }
    old = RailsErrorDashboard::EventCount.bucket_for(3.days.ago)
    logs.ids.each { |id| RailsErrorDashboard::ErrorOccurrence.create!(error_log_id: id, occurred_at: old + 1.minute) }
    late = identities.map { |identity| entry(identity, buckets: { old.to_i.to_s => 5 }) }

    flushed, deleted = LockRace.between(
      -> { flush(late) }, -> { RailsErrorDashboard::RetentionCleanupJob.delete_old_occurrences(1.day.ago) },
      pausing_after: /\AINSERT INTO "#{buckets.table_name}"/
    )

    expect(flushed).to include(success: true, reconciled: 15, failed: 0)
    expect(deleted).to eq(3)
    expect(buckets.where(bucket_at: old).pluck(:count)).to eq([ 6 ] * 3)
  end

  describe "the backfills" do
    it "fills resolved_at beside a flush that reopens the same groups" do
      groups = seeded_groups(status: "resolved", resolved: true, resolved_at: nil)

      flushed, filled = LockRace.behind(
        groups.second, -> { flush }, -> { scanning_the_table { RailsErrorDashboard::Commands::BackfillResolvedAt.call } }
      )

      expect(flushed).to include(success: true, reconciled: 15, failed: 0)
      expect(filled).to eq(updated: 0)
      expect(logs.pluck(:status, :resolved_at)).to eq([ [ "new", nil ] ] * 3)
    end

    it "fills the environment beside a flush that gives the same groups theirs" do
      groups = seeded_groups(environment: nil, environment_info: { rails_env: "staging" }.to_json)

      flushed, filled = LockRace.behind(
        groups.second, -> { flush }, -> { scanning_the_table { RailsErrorDashboard::Commands::BackfillEnvironments.call } }
      )

      expect(flushed).to include(success: true, reconciled: 15, failed: 0)
      expect(filled).to eq(updated: 0, left: 0)
      expect(logs.pluck(:environment)).to eq([ Rails.env.to_s ] * 3)
    end
  end
end
