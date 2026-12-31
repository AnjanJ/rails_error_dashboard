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

  # The groups are claimed first: under a lock that is let go at once, each
  # takes a hash no capture or flush looks for. Then their dependents go, with
  # no group locked, and last the groups, with what was stored on them since.
  describe "while something is stored on the groups it deletes", :non_transactional do
    self.use_transactional_tests = false

    let(:retention) { RailsErrorDashboard::RetentionCleanupJob }
    let(:error) { ArgumentError.new("raced").tap { |raised| raised.set_backtrace([ "#{Rails.root}/app/models/order.rb:3:in 'load'" ]) } }
    let(:claim) { /\AUPDATE .*deleting:/ }
    let(:lock) { /\ASELECT .*[`"]#{logs.table_name}[`"].* FOR UPDATE/ }

    before do
      skip "PostgreSQL and MySQL: SQLite has one writer at a time" if logs.connection.adapter_name.match?(/sqlite/i)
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

    def delete_from(model) = /\ADELETE FROM [`"]#{model.table_name}[`"]/

    def nothing_left(*ids)
      expect(logs.where(id: ids)).to be_empty
      expect(dependents_of(ids).values.uniq).to eq([ 0 ])
    end

    # A captured error with one of everything, last seen 60 days ago.
    def expired_group(status)
      group = capture
      RailsErrorDashboard::ErrorOccurrenceContext.create!(error_log: group, error_occurrence: group.error_occurrences.first,
                                                          system_health: "{}", created_at: Time.current)
      comment_on(group)
      group.update_columns(status: status, resolved: status == "resolved", occurred_at: 60.days.ago, last_seen_at: 60.days.ago)
      group
    end

    def deleting_expired = -> { retention.delete_with_dependents(retention.expired_scope(30.days.ago)) }

    # An expired group that recurred after its occurrences and comment were
    # deleted was counted on again, and stayed, without them.
    %w[resolved wont_fix].each do |status|
      it "gives a #{status} error that recurs while retention deletes it a new group (hardening-1-0-rc2/REQ-133)" do
        group = expired_group(status)
        captured = nil

        deleted = LockRace.while_paused(deleting_expired, after: delete_from(RailsErrorDashboard::ErrorComment)) do
          # Finishes while the delete stands still.
          captured = LockRace.elsewhere { capture }
        end

        expect(captured).to have_attributes(occurrence_count: 1, status: "new")
        expect(captured.id).not_to eq(group.id)
        expect(deleted).to eq(1)
        nothing_left(group.id)
        expect(dependents_of([ captured.id ])).to include(occurrences: 1)
      end

      it "keeps a #{status} error that recurred before retention had it, with all that is stored on it (hardening-1-0-rc2/REQ-133)" do
        group = expired_group(status)
        stored = group.error_hash

        captured, deleted = LockRace.between(-> { capture }, deleting_expired,
                                             pausing_after: /\AUPDATE [`"]#{logs.table_name}[`"]/)

        expect(captured).to have_attributes(id: group.id, occurrence_count: 2, error_hash: stored)
        expect(deleted).to eq(0)
        expect(logs.find(group.id).error_hash).to eq(stored)
        expect(dependents_of([ group.id ])).to include(occurrences: 2, contexts: 1, comments: 1)
      end
    end

    it "gives a capture that waits for the claim a new group (hardening-1-0-rc2/REQ-133)" do
      group = capture

      deleted, captured = LockRace.between(-> { described_class.call([ group.id ]) }, -> { capture }, pausing_after: claim)

      expect(captured).to have_attributes(occurrence_count: 1)
      expect(captured.id).not_to eq(group.id)
      expect(deleted).to include(success: true, count: 1, errors: [])
      nothing_left(group.id)
    end

    # A capture waits for its group's lock, and one group's occurrences can
    # take seconds to delete.
    it "lets a capture through while it deletes the occurrences (hardening-1-0-rc2/REQ-133)" do
      group = capture
      captured = nil

      deleted = LockRace.while_paused(-> { described_class.call([ group.id ]) },
                                      after: delete_from(RailsErrorDashboard::ErrorOccurrence)) do
        captured = LockRace.elsewhere { capture }
      end

      expect(captured).to have_attributes(occurrence_count: 1)
      expect(captured.id).not_to eq(group.id)
      expect(deleted).to include(success: true, count: 1, errors: [])
      nothing_left(group.id)
    end

    it "gives a storm flush that waits for the claim a new group (hardening-1-0-rc2/REQ-133)" do
      now = Time.current.iso8601
      entry = { "error_class" => "StormError", "message" => "raced", "first_app_frame" => "app/models/order.rb",
                "controller_name" => "orders", "action_name" => "show", "count" => 7,
                "first_seen_at" => now, "last_seen_at" => now, "opaque_identity" => "a" * 64 }
      flush = ->(batch) { RailsErrorDashboard::Commands::FlushStormCounts.call(entries: [ entry ], batch_id: batch) }
      flush.call("first")
      group = logs.sole

      deleted, flushed = LockRace.between(-> { described_class.call([ group.id ]) }, -> { flush.call("second") }, pausing_after: claim)

      expect(flushed).to include(success: true, reconciled: 7, failed: 0)
      expect(deleted).to include(success: true, count: 1, errors: [])
      expect(logs.sole).to have_attributes(error_hash: group.error_hash, occurrence_count: 7)
      expect(logs.sole.id).not_to eq(group.id)
      nothing_left(group.id)
    end

    # One that counted on the group before the claim stores its occurrence
    # after it.
    it "deletes the occurrence a capture adds after the others went (hardening-1-0-rc2/REQ-127)" do
      group = capture

      deleted = LockRace.while_paused(-> { described_class.call([ group.id ]) },
                                      after: delete_from(RailsErrorDashboard::ErrorOccurrence)) do
        LockRace.elsewhere { RailsErrorDashboard::ErrorOccurrence.create!(error_log_id: group.id, occurred_at: Time.current) }
      end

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

      deleted, commented = LockRace.between(deleting_expired, -> { comment_on(group) },
                                            pausing_after: delete_from(RailsErrorDashboard::ErrorComment))

      expect(commented).to eq(group)
      expect(deleted).to eq(1)
      nothing_left(group.id)
    end

    # Locked twice: for the claim, and to delete it. From there on nothing may
    # be stored on the group.
    it "keeps a comment out once it holds the group to delete it (hardening-1-0-rc2/REQ-127)" do
      group = error_with_dependents
      comment = nil

      deleted = LockRace.while_paused(-> { described_class.call([ group.id ]) }, after: lock, nth: 2) do
        comment = LockRace.connected { comment_on(group) }
        LockRace.wait_until("the comment never waited") { LockRace.waiting >= 1 }
      end

      expect(LockRace.finish(comment)).to eq(:refused)
      expect(deleted).to include(success: true, count: 1, errors: [])
      nothing_left(group.id)
    end
  end

  # A process that dies between the claim and the end of the delete.
  describe "after a delete that stopped half way" do
    let(:retention) { RailsErrorDashboard::RetentionCleanupJob }
    let(:config) { RailsErrorDashboard.configuration }

    after { RailsErrorDashboard.reset_configuration! }

    def left_behind
      error_with_dependents.tap do |group|
        allow(retention).to receive(:delete_dependents_of).and_raise(SignalException, "KILL")
        expect { described_class.call([ group.id ]) }.to raise_error(SignalException)
        allow(retention).to receive(:delete_dependents_of).and_call_original
        expect(logs.find(group.id).error_hash).to eq("deleting:#{group.id}")
      end
    end

    [ nil, 90 ].each do |days|
      it "is finished by the retention job, with retention_days #{days.inspect} (hardening-1-0-rc2/REQ-133)" do
        config.retention_days = days
        live = error_with_dependents
        group = left_behind
        allow(RailsErrorDashboard::Services::AnalyticsCacheManager).to receive(:clear)

        expect(retention.new.perform).to eq(1)

        expect(logs.ids).to eq([ live.id ])
        expect(dependents_of([ group.id ]).values.uniq).to eq([ 0 ])
        expect(dependents_of([ live.id ])).to include(occurrences: 1, comments: 1)
        expect(RailsErrorDashboard::Services::AnalyticsCacheManager).to have_received(:clear)
      end
    end

    it "is finished by deleting the error again (hardening-1-0-rc2/REQ-133)" do
      group = left_behind

      expect(described_class.call([ group.id ])).to include(success: true, count: 1)
      expect(logs.exists?(group.id)).to be(false)
    end

    it "doesn't keep retention from expiring errors when it can't be finished (hardening-1-0-rc2/REQ-133)" do
      config.retention_days = 90
      left_behind
      expired = create(:error_log, occurred_at: 100.days.ago, last_seen_at: 100.days.ago)
      allow(retention).to receive(:claimed_scope).and_raise(ActiveRecord::StatementInvalid, "boom")
      allow(RailsErrorDashboard::Logger).to receive(:error)

      expect(retention.new.perform).to eq(1)

      expect(logs.exists?(expired.id)).to be(false)
      expect(RailsErrorDashboard::Logger).to have_received(:error).with(/unfinished deletes failed: ActiveRecord::StatementInvalid/)
    end
  end

  # 1,000 errors are committed at a time, so those before the failure are gone.
  describe "when it fails part way" do
    let(:retention) { RailsErrorDashboard::RetentionCleanupJob }
    let(:cache) { RailsErrorDashboard::Services::AnalyticsCacheManager }
    let(:dispatched) { [] }
    let(:ids) do
      template = create(:error_log).attributes.except("id", *logs.columns.select(&:virtual?).map(&:name))
      logs.insert_all(Array.new(2_499) { |i| template.merge("error_hash" => format("%016x", i + 1)) })
      logs.order(:id).ids
    end

    before do
      ids
      allow(RailsErrorDashboard::PluginRegistry).to receive(:dispatch) { |*event| dispatched << event }
      allow(cache).to receive(:clear)
    end

    # The dependents of the nth 1,000 errors can't be deleted.
    def fail_at(nth)
      claims = []
      allow(retention).to receive(:claim).and_wrap_original { |original, batch| original.call(batch).tap { |claimed| claims << claimed } }
      allow(retention).to receive(:delete_dependents_of).and_wrap_original do |original, given|
        raise ActiveRecord::ConnectionFailed, "gone away" if claims.size == nth

        original.call(given)
      end
      claims
    end

    it "stops there, and reports and announces the errors that went (hardening-1-0-rc2/REQ-126)" do
      claims = fail_at(2)

      expect(described_class.call(ids)).to eq(success: false, count: 1_000, total: 2_500, errors: [ "gone away" ])

      expect(claims.size).to eq(2)
      expect(logs.order(:id).ids).to eq(ids.drop(1_000))
      expect(dispatched).to contain_exactly([ :on_errors_batch_deleted, match_array(ids.first(1_000)) ])
      expect(cache).to have_received(:clear).once
    end

    it "announces nothing when none went (hardening-1-0-rc2/REQ-126)" do
      fail_at(1)

      expect(described_class.call(ids)).to eq(success: false, count: 0, total: 2_500, errors: [ "gone away" ])

      expect(logs.count).to eq(2_500)
      expect(dispatched).to eq([])
      expect(cache).not_to have_received(:clear)
    end

    it "deletes the rest when it is asked again (hardening-1-0-rc2/REQ-126)" do
      fail_at(2)
      described_class.call(ids)
      allow(retention).to receive(:delete_dependents_of).and_call_original

      expect(described_class.call(ids)).to eq(success: true, count: 1_500, total: 2_500, errors: [])

      expect(logs.count).to eq(0)
      expect(dispatched.map(&:last)).to contain_exactly(match_array(ids.first(1_000)), match_array(ids.drop(1_000)))
    end
  end

  # A retention run finishes every claim it finds, since the process that made
  # it may have died. One made by a delete still at work is that delete's.
  describe "when a retention run finishes its claims" do
    let(:retention) { RailsErrorDashboard::RetentionCleanupJob }
    let(:dispatched) { [] }
    let(:ids) { Array.new(3) { error_with_dependents.id } }

    before { allow(RailsErrorDashboard::PluginRegistry).to receive(:dispatch) { |*event| dispatched << event } }

    # Runs the block once, between the claim and the delete of the dependents.
    def after_the_claim
      ran = false
      allow(retention).to receive(:delete_dependents_of).and_wrap_original do |original, given|
        unless ran
          ran = true
          yield
        end
        original.call(given)
      end
    end

    def finish_claims(expected) = expect(retention.new.perform).to(eq(expected))

    it "counts and announces them all, once (hardening-1-0-rc2/REQ-159)" do
      ids
      after_the_claim { finish_claims(3) }

      expect(described_class.call(ids)).to eq(success: true, count: 3, total: 3, errors: [])
      expect(logs.where(id: ids)).to be_empty
      expect(dispatched).to contain_exactly([ :on_errors_batch_deleted, match_array(ids) ])
    end

    it "counts and announces them when it fails afterwards (hardening-1-0-rc2/REQ-159)" do
      ids
      after_the_claim do
        finish_claims(3)
        raise ActiveRecord::ConnectionFailed, "gone away"
      end

      expect(described_class.call(ids)).to eq(success: false, count: 3, total: 3, errors: [ "gone away" ])
      expect(dispatched).to contain_exactly([ :on_errors_batch_deleted, match_array(ids) ])
    end

    it "counts and announces them when it starts over after a deadlock (hardening-1-0-rc2/REQ-159)" do
      ids
      after_the_claim do
        finish_claims(3)
        raise ActiveRecord::Deadlocked, "deadlock detected"
      end
      # The deadlock ends no transaction here: the example's own is open.
      allow(logs).to receive(:current_transaction).and_return(ActiveRecord::ConnectionAdapters::NullTransaction.new)

      expect(described_class.call(ids)).to eq(success: true, count: 3, total: 3, errors: [])
      expect(dispatched).to contain_exactly([ :on_errors_batch_deleted, match_array(ids) ])
    end

    it "leaves the errors another delete had claimed to that one (hardening-1-0-rc2/REQ-159)" do
      retention.send(:claim, logs.where(id: ids.first(2)))
      after_the_claim { finish_claims(3) }

      expect(described_class.call(ids)).to eq(success: true, count: 1, total: 3, errors: [])
      expect(dispatched).to eq([ [ :on_errors_batch_deleted, [ ids.last ] ] ])
    end

    it "reports what it knows when it can't look for them (hardening-1-0-rc2/REQ-159)" do
      ids
      after_the_claim do
        finish_claims(3)
        allow(logs).to receive(:where).and_call_original
        allow(logs).to receive(:where).with(id: match_array(ids)).and_raise(ActiveRecord::ConnectionFailed, "gone away")
      end

      expect(described_class.call(ids)).to eq(success: false, count: 0, total: 3, errors: [ "gone away" ])
      expect(dispatched).to eq([])
    end

    it "counts and announces them with the two at work at once (hardening-1-0-rc2/REQ-159)", :non_transactional do
      skip "PostgreSQL and MySQL: SQLite has one writer at a time" if logs.connection.adapter_name.match?(/sqlite/i)
      ids

      # Its occurrences are gone, and it holds no lock.
      result = LockRace.while_paused(-> { described_class.call(ids) },
                                     after: /\ASELECT .*#{RailsErrorDashboard::ErrorOccurrenceContext.table_name}/) do
        LockRace.elsewhere { finish_claims(3) }
      end

      expect(result).to eq(success: true, count: 3, total: 3, errors: [])
      expect(dispatched).to contain_exactly([ :on_errors_batch_deleted, match_array(ids) ])
    end
  end

  # A capture can hold two groups in an order it can't choose, so a delete that
  # takes them by id can still deadlock with it, and the database may end the
  # delete rather than the capture.
  describe "when the database ends it as a deadlock" do
    let(:retention) { RailsErrorDashboard::RetentionCleanupJob }
    let(:dispatched) { [] }

    before { allow(RailsErrorDashboard::PluginRegistry).to receive(:dispatch) { |*event| dispatched << event } }

    # The first `times` deletes end as a deadlock, after the groups in
    # `committed` went: a delete commits 1,000 groups at a time.
    def deadlock_deletes(times, committed: [])
      tries = []
      allow(retention).to receive(:delete_with_dependents).and_wrap_original do |original, scope, &block|
        tries << true
        next original.call(scope, &block) if tries.size > times

        original.call(logs.where(id: committed), &block) if committed.any?
        raise ActiveRecord::Deadlocked, "deadlock detected"
      end
      tries
    end

    it "tries once more, and tells the plugins once (hardening-1-0-rc2/REQ-126)" do
      ids = Array.new(2) { error_with_dependents.id }
      tries = deadlock_deletes(1)

      expect(described_class.call(ids)).to eq(success: true, count: 2, total: 2, errors: [])
      expect(tries.size).to eq(2)
      expect(logs.where(id: ids)).to be_empty
      expect(dispatched).to contain_exactly([ :on_errors_batch_deleted, match_array(ids) ])
    end

    it "counts the errors that went before the deadlock (hardening-1-0-rc2/REQ-126)" do
      ids = Array.new(3) { error_with_dependents.id }
      deadlock_deletes(1, committed: ids.first(2))

      expect(described_class.call(ids)).to eq(success: true, count: 3, total: 3, errors: [])
      expect(dispatched).to contain_exactly([ :on_errors_batch_deleted, match_array(ids) ])
    end

    it "doesn't count an error something else deleted meanwhile (hardening-1-0-rc2/REQ-126)" do
      ids = Array.new(3) { create(:error_log).id }
      tries = 0
      allow(retention).to receive(:delete_with_dependents).and_wrap_original do |original, scope, &block|
        next original.call(scope, &block) if (tries += 1) > 1

        logs.where(id: ids.first).delete_all
        raise ActiveRecord::Deadlocked, "deadlock detected"
      end

      expect(described_class.call(ids)).to eq(success: true, count: 2, total: 3, errors: [])
      expect(dispatched).to contain_exactly([ :on_errors_batch_deleted, match_array(ids.drop(1)) ])
    end

    it "reports a second deadlock as a failure (hardening-1-0-rc2/REQ-126)" do
      ids = Array.new(2) { error_with_dependents.id }
      tries = deadlock_deletes(5)

      expect(described_class.call(ids)).to eq(success: false, count: 0, total: 2, errors: [ "deadlock detected" ])
      expect(tries.size).to eq(2)
      expect(logs.where(id: ids).count).to eq(2)
      expect(dispatched).to eq([])
    end

    # The deadlock ended the caller's transaction too, so there is nothing left
    # to try again in.
    it "doesn't try again inside a caller's transaction (hardening-1-0-rc2/REQ-126)" do
      ids = [ error_with_dependents.id ]
      tries = deadlock_deletes(1)

      expect(logs.transaction { described_class.call(ids) }).to include(success: false, count: 0)
      expect(tries.size).to eq(1)
    end

    it "doesn't try again after any other error (hardening-1-0-rc2/REQ-126)" do
      tries = []
      allow(retention).to receive(:delete_with_dependents) { tries << true; raise ActiveRecord::StatementInvalid, "gone" }

      expect(described_class.call([ error_with_dependents.id ])).to include(success: false, errors: [ "gone" ])
      expect(tries.size).to eq(1)
    end

    describe "beside a capture that holds the later of its groups", :non_transactional do
      self.use_transactional_tests = false

      let(:application) do
        RailsErrorDashboard::Application.find_or_create_by_name(RailsErrorDashboard.resolved_application_name)
      end

      before do
        unless logs.connection.adapter_name.downcase == "postgresql"
          skip "PostgreSQL only: the interleaving is read from pg_stat_activity"
        end
        RailsErrorDashboard.reset_configuration!
        RailsErrorDashboard.configuration.async_logging = false
        RailsErrorDashboard.configuration.enable_storm_protection = false
        allow(RailsErrorDashboard::Services::ErrorBroadcaster).to receive(:available?).and_return(false)
        allow(RailsErrorDashboard::Services::ErrorHashGenerator).to receive(:identities)
          .and_return({ v2: nil, v1: nil, custom: "deadlocked" })
      end

      after { RailsErrorDashboard.reset_configuration! }

      def group(seen, **columns)
        logs.create!(
          application_id: application.id, error_type: "ArgumentError", message: "deadlock", error_hash: "deadlocked",
          environment: RailsErrorDashboard.configuration.current_environment, occurred_at: seen, first_seen_at: seen,
          last_seen_at: seen, occurrence_count: 3, status: "resolved", resolved: true, resolved_at: seen
        ).tap { |row| row.update_columns(group_window: nil, **columns) }
      end

      # PostgreSQL ends the first of the two whose deadlock_timeout runs out.
      def giving_up_after(timeout)
        logs.connection.execute("SET deadlock_timeout = '#{timeout}'")
        yield
      ensure
        logs.connection.execute("RESET deadlock_timeout")
      end

      it "deletes them once the capture is done (hardening-1-0-rc2/REQ-126)" do
        # The capture reopens the later one, and meets the earlier, which is
        # open with the same identity.
        earlier = group(3.days.ago, resolved: false, status: "new", resolved_at: nil)
        later = group(5.days.ago)
        error = ArgumentError.new("deadlock").tap { |raised| raised.set_backtrace([ "#{Rails.root}/app/models/order.rb:3:in 'load'" ]) }
        refused = []
        counter = ActiveSupport::Notifications.subscribe("sql.active_record") do |*, payload|
          refused << payload[:sql] if payload[:exception_object].is_a?(ActiveRecord::Deadlocked)
        end

        captured, deleted = LockRace.between(
          -> { giving_up_after("30s") { RailsErrorDashboard::Commands::LogError.call(error, {}) } },
          -> { giving_up_after("50ms") { described_class.call([ earlier.id, later.id ]) } },
          pausing_after: /\ASAVEPOINT/
        )

        # One deadlock, and the delete lost it.
        expect(refused).to contain_exactly(/\ASELECT .*#{logs.table_name}.* FOR UPDATE/)
        expect(captured).to have_attributes(id: earlier.id, occurrence_count: 4)
        expect(deleted).to eq(success: true, count: 2, total: 2, errors: [])
        expect([ logs.count, dependents_of([ earlier.id, later.id ]).values.uniq ]).to eq([ 0, [ 0 ] ])
      ensure
        ActiveSupport::Notifications.unsubscribe(counter) if counter
      end
    end
  end
end
