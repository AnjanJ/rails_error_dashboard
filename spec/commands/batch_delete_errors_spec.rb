# frozen_string_literal: true

require "rails_helper"
require "support/lock_race"

# A batch delete removes the errors and everything that references them, in
# batches and without loading each row, then tells the plugins which ids went.
RSpec.describe RailsErrorDashboard::Commands::BatchDeleteErrors, "deleting in batches" do
  let(:logs) { RailsErrorDashboard::ErrorLog }

  def error_with_dependents
    error = create(:error_log)
    occurrence = create(:error_occurrence, error_log: error)
    RailsErrorDashboard::ErrorOccurrenceContext.create!(error_occurrence: occurrence, error_log: error, system_health: "{}",
                                                        created_at: Time.current)
    RailsErrorDashboard::ErrorComment.create!(error_log: error, author_name: "Ops", body: "Looking into it")
    RailsErrorDashboard::EventCount.create!(error_log_id: error.id, count: 2,
                                            bucket_at: RailsErrorDashboard::EventCount.bucket_for(Time.current))
    error
  end

  def dependents_of(ids)
    patterns = RailsErrorDashboard::CascadePattern
    {
      occurrences: RailsErrorDashboard::ErrorOccurrence.where(error_log_id: ids).count,
      contexts: RailsErrorDashboard::ErrorOccurrenceContext.where(error_log_id: ids).count,
      comments: RailsErrorDashboard::ErrorComment.where(error_log_id: ids).count,
      event_counts: RailsErrorDashboard::EventCount.where(error_log_id: ids).count,
      cascade_patterns: patterns.where(parent_error_id: ids).or(patterns.where(child_error_id: ids)).count
    }
  end

  it "deletes the errors and their occurrences, contexts, comments, cascade patterns and event counts (hardening-1-0-rc2/REQ-27)" do
    first, second, kept = Array.new(3) { error_with_dependents }
    create(:cascade_pattern, parent_error: first, child_error: second)
    create(:cascade_pattern, parent_error: kept, child_error: first)
    create(:cascade_pattern, parent_error: kept, child_error: create(:error_log))
    ids = [ first.id, second.id ]

    result = described_class.call(ids)

    expect(result).to include(success: true, count: 2, total: 2)
    expect(logs.where(id: ids)).to be_empty
    expect(dependents_of(ids)).to eq(occurrences: 0, contexts: 0, comments: 0, event_counts: 0, cascade_patterns: 0)
    expect(dependents_of([ kept.id ])).to eq(occurrences: 1, contexts: 1, comments: 1, event_counts: 1, cascade_patterns: 1)
  end

  it "loads none of the rows it deletes (hardening-1-0-rc2/REQ-27)" do
    ids = Array.new(3) { error_with_dependents.id }
    create(:cascade_pattern, parent_error_id: ids[0], child_error_id: ids[1])
    loaded = []
    callback = ->(*, payload) { loaded << payload[:class_name] }

    ActiveSupport::Notifications.subscribed(callback, "instantiation.active_record") { described_class.call(ids) }

    expect(logs.where(id: ids)).to be_empty
    expect(loaded.grep(/\ARailsErrorDashboard::/)).to be_empty
  end

  it "deletes 1,000 errors at a time (hardening-1-0-rc2/REQ-27)" do
    # Generated columns (group_identity on MySQL) can't be written, and
    # insert_all, unlike save, doesn't leave them out.
    template = create(:error_log).attributes.except("id", *logs.columns.select(&:virtual?).map(&:name))
    logs.insert_all(Array.new(1_000) { |i| template.merge("error_hash" => format("%016x", i + 1)) })
    ids = logs.pluck(:id)
    deletes = []
    callback = lambda do |*, payload|
      deletes << payload[:sql] if payload[:sql].match?(/\ADELETE FROM [`"]?#{logs.table_name}[`"]? /i)
    end

    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") { described_class.call(ids) }

    expect(ids.size).to eq(1_001)
    expect(logs.count).to eq(0)
    expect(deletes.size).to eq(2)
  end

  it "dispatches on_errors_batch_deleted with the ids it deleted (hardening-1-0-rc2/REQ-28)" do
    ids = Array.new(2) { error_with_dependents.id }
    dispatched = []
    allow(RailsErrorDashboard::PluginRegistry).to receive(:dispatch) { |event, payload| dispatched << [ event, payload ] }

    described_class.call(ids + [ 0 ])

    expect(dispatched.map(&:first)).to eq([ :on_errors_batch_deleted ])
    expect(dispatched.first.last).to match_array(ids)
  end

  # The dependents go first, then the groups. What is stored on a group in
  # between held a foreign key to it, and the delete of the group failed.
  describe "while something is stored on the groups it deletes", :non_transactional do
    self.use_transactional_tests = false

    let(:retention) { RailsErrorDashboard::RetentionCleanupJob }
    let(:error) { ArgumentError.new("raced").tap { |raised| raised.set_backtrace([ "#{Rails.root}/app/models/order.rb:3:in 'load'" ]) } }

    before do
      unless logs.connection.adapter_name.downcase == "postgresql"
        skip "PostgreSQL only: the interleaving is read from pg_stat_activity"
      end
      RailsErrorDashboard.reset_configuration!
      RailsErrorDashboard.configuration.async_logging = false
      RailsErrorDashboard.configuration.enable_storm_protection = false
      allow(RailsErrorDashboard::Services::ErrorBroadcaster).to receive(:available?).and_return(false)
    end

    after { RailsErrorDashboard.reset_configuration! }

    def capture = RailsErrorDashboard::Commands::LogError.call(error, {})

    def comment_on(group)
      RailsErrorDashboard::Commands::AddErrorComment.call(group.id, author_name: "Ops", body: "Still looking")
    rescue ActiveRecord::InvalidForeignKey
      :refused
    end

    def delete_from(model) = /\ADELETE FROM "#{model.table_name}"/

    def nothing_left(*ids)
      expect(logs.where(id: ids)).to be_empty
      expect(dependents_of(ids).values.uniq).to eq([ 0 ])
    end

    it "deletes the occurrence a capture adds after the others went (hardening-1-0-rc2/REQ-127)" do
      group = capture

      deleted, captured = LockRace.between(-> { described_class.call([ group.id ]) }, -> { capture },
                                           pausing_after: delete_from(RailsErrorDashboard::ErrorOccurrence))

      # Counted on the group before the group went.
      expect(captured).to have_attributes(id: group.id, occurrence_count: 2)
      expect(deleted).to include(success: true, count: 1, errors: [])
      nothing_left(group.id)
    end

    it "deletes the comment added after the others went (hardening-1-0-rc2/REQ-127)" do
      group = error_with_dependents

      deleted, commented = LockRace.between(-> { described_class.call([ group.id ]) }, -> { comment_on(group) },
                                            pausing_after: delete_from(RailsErrorDashboard::ErrorComment))

      expect(commented).to eq(group)
      expect(deleted).to include(success: true, count: 1, errors: [])
      nothing_left(group.id)
    end

    it "deletes an expired error that is commented on meanwhile (hardening-1-0-rc2/REQ-127)" do
      group = error_with_dependents
      group.update_columns(occurred_at: 60.days.ago, last_seen_at: 60.days.ago)
      expired = retention.expired_scope(30.days.ago)

      deleted, commented = LockRace.between(-> { retention.delete_with_dependents(expired) }, -> { comment_on(group) },
                                            pausing_after: delete_from(RailsErrorDashboard::ErrorComment))

      expect(commented).to eq(group)
      expect(deleted).to eq(1)
      nothing_left(group.id)
    end

    # The second look at the comments, by the ids it holds, is the last: from
    # there on nothing may be stored on the group.
    it "keeps a comment out once it holds the group (hardening-1-0-rc2/REQ-127)" do
      group = error_with_dependents
      last_look = /\ASELECT (?!.*IN \(SELECT).*FROM "#{RailsErrorDashboard::ErrorComment.table_name}"/

      deleted, commented = LockRace.between(-> { described_class.call([ group.id ]) }, -> { comment_on(group) },
                                            pausing_after: last_look)

      expect(commented).to eq(:refused)
      expect(deleted).to include(success: true, count: 1, errors: [])
      nothing_left(group.id)
    end

    # A capture waits for its group's lock. One group's occurrences can take
    # seconds to delete, so most of them go before the group is held.
    it "lets a capture through while it deletes the occurrences (hardening-1-0-rc2/REQ-127)" do
      group = capture
      deleting = Queue.new
      go = Queue.new
      gate = ActiveSupport::Notifications.subscribe("sql.active_record") do |*, payload|
        next unless Thread.current[:deleting] && payload[:sql].match?(delete_from(RailsErrorDashboard::ErrorOccurrence))

        Thread.current[:deleting] = false
        deleting << true
        go.pop(timeout: LockRace::WAIT)
      end
      delete = LockRace.connected { Thread.current[:deleting] = true; described_class.call([ group.id ]) }
      deleting.pop(timeout: LockRace::WAIT) || raise("the delete never reached the occurrences")

      # Finishes while the delete stands still.
      expect(LockRace.elsewhere { capture }).to have_attributes(id: group.id, occurrence_count: 2)
      go << true
      expect(LockRace.finish(delete)).to include(success: true, count: 1, errors: [])
      nothing_left(group.id)
    ensure
      ActiveSupport::Notifications.unsubscribe(gate) if gate
      go << true
      delete&.join(LockRace::WAIT)
    end
  end
end
