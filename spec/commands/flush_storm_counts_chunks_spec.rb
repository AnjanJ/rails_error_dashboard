# frozen_string_literal: true

require "rails_helper"

# hardening-1-0-rc2/REQ-116. A storm flush applied its whole batch in one
# transaction, so every group it touched stayed locked until the last one was
# written: a sync capture of one of them waited out the whole flush. It now
# commits a chunk of groups at a time, each claimed in the ledger with its
# counts, so a retry or a replay applies each chunk exactly once.
RSpec.describe RailsErrorDashboard::Commands::FlushStormCounts, "in chunks" do
  let(:logs) { RailsErrorDashboard::ErrorLog }
  let(:ledger) { RailsErrorDashboard::StormFlushBatch }
  let(:generator) { RailsErrorDashboard::Services::ErrorHashGenerator }
  let(:application) do
    RailsErrorDashboard::Application.find_or_create_by_name(RailsErrorDashboard.resolved_application_name)
  end

  before do
    RailsErrorDashboard.reset_configuration!
    allow(RailsErrorDashboard::Services::ErrorBroadcaster).to receive(:available?).and_return(false)
    application
  end

  after { RailsErrorDashboard.reset_configuration! }

  def hash_of(identity) = generator.complete(identity, application.id)

  def entry(identity, count: 5)
    now = Time.current.iso8601
    {
      "error_class" => "ChunkError", "message" => "chunk", "first_app_frame" => "app/models/order.rb",
      "controller_name" => "orders", "action_name" => "show", "count" => count,
      "first_seen_at" => now, "last_seen_at" => now, "opaque_identity" => identity
    }
  end

  # Six groups, in the order of their hashes: the order the chunks are cut in.
  let(:identities) { %w[a b c d e f].map { |name| name * 64 }.sort_by { |identity| hash_of(identity) } }
  let(:entries) { identities.map { |identity| entry(identity) } }

  def counts = identities.map { |identity| logs.find_by(error_hash: hash_of(identity))&.occurrence_count }

  context "with two groups a chunk" do
    before { stub_const("#{described_class}::CHUNK_SIZE", 2) }

    it "claims each chunk in the ledger with its counts (hardening-1-0-rc2/REQ-116)" do
      result = described_class.call(entries: entries.reverse, batch_id: "three-chunks")

      expect(result).to include(success: true, reconciled: 30, failed: 0)
      expect(counts).to eq([ 5 ] * 6)
      expect(ledger.order(:id).pluck(:entry_count, :occurrences_applied)).to eq([ [ 2, 10 ] ] * 3)
    end

    it "stores every count once when a transient failure in the third chunk is retried (hardening-1-0-rc2/REQ-116)" do
      fifth = hash_of(identities[4])
      failed_once = false
      allow_any_instance_of(described_class).to receive(:reconcile_entry).and_wrap_original do |original, flushed, app|
        if !failed_once && generator.complete(flushed["opaque_identity"], app.id) == fifth
          failed_once = true
          raise ActiveRecord::ConnectionNotEstablished, "store went away"
        end
        original.call(flushed, app)
      end
      episode = { "started_at" => 1.minute.ago.iso8601 }

      first = described_class.call(entries: entries, batch_id: "retried", episode: episode)
      expect(first).to include(success: false, retryable: true, reconciled: 20)
      expect(counts).to eq([ 5, 5, 5, 5, nil, nil ])

      retried = described_class.call(entries: entries, batch_id: "retried", episode: episode)
      expect(retried).to include(success: true, reconciled: 10)
      expect(counts).to eq([ 5 ] * 6)
      expect(ledger.count).to eq(3)
      # The episode counts the chunks the failed attempt committed as well.
      expect(RailsErrorDashboard::StormEvent.sum(:events_counted_only)).to eq(30)
    end

    it "stores nothing when a flush it applied is delivered again (hardening-1-0-rc2/REQ-116)" do
      described_class.call(entries: entries, batch_id: "replayed")

      expect(described_class.call(entries: entries, batch_id: "replayed")).to include(already_applied: true)
      expect(counts).to eq([ 5 ] * 6)
    end

    it "stores nothing for a batch rc.2 applied whole and a queue delivers again after the upgrade (hardening-1-0-rc2/REQ-116)" do
      ledger.create!(digest: ledger.digest_for(entries: entries, batch_id: "from-rc2"),
                     entry_count: 6, occurrences_applied: 30, applied_at: Time.current)

      expect(described_class.call(entries: entries, batch_id: "from-rc2")).to include(already_applied: true)
      expect(logs.count).to eq(0)
    end

    it "stores nothing twice for a replayed batch that carries no id (hardening-1-0-rc2/REQ-116)" do
      described_class.call(entries: entries)
      described_class.call(entries: entries)

      expect(counts).to eq([ 5 ] * 6)
    end

    it "keeps the entries of one group in one chunk (hardening-1-0-rc2/REQ-116)" do
      doubled = entries.flat_map { |flushed| [ flushed, flushed.merge("count" => 1) ] }

      expect(described_class.call(entries: doubled.shuffle(random: Random.new(4)), batch_id: "pairs"))
        .to include(success: true, reconciled: 36)
      expect(counts).to eq([ 6 ] * 6)
      expect(logs.count).to eq(6)
      expect(ledger.pluck(:entry_count)).to eq([ 4 ] * 3)
    end
  end

  it "claims a batch of one chunk under the batch's own digest, as before (hardening-1-0-rc2/REQ-116)" do
    described_class.call(entries: entries, batch_id: "one-chunk")

    expect(ledger.pluck(:digest)).to eq([ ledger.digest_for(entries: entries, batch_id: "one-chunk") ])
  end

  # A sync capture of the first group a 1,000-group flush locks, while the
  # flush runs. Each group is made to take 2 ms, so the flush holds its first
  # group about 2 s in one transaction and about 0.2 s in a chunk of 100.
  #
  # The example asks for an order, not a time (hardening-1-0-rc2/REQ-106): the
  # capture is stored before the flush reaches the last group it locks. In one
  # transaction it can't be, since the capture waits for the commit, which
  # stores the last group's count with the first's.
  describe "a sync capture of a group in a flush", :non_transactional do
    self.use_transactional_tests = false

    let(:error_class) { stub_const("ChunkWaitError", Class.new(StandardError)) }
    let(:exceptions) do
      Array.new(1_000) do |n|
        error_class.new("chunk wait #{n.to_s(26).tr('0-9a-p', 'a-z')}").tap do |error|
          error.set_backtrace([ "app/models/order.rb:10:in `call'" ])
        end
      end
    end
    let(:flushed) do
      exceptions.map do |error|
        entry(nil, count: 1).merge(StormEntryIdentity.for(error), "message" => error.message)
      end
    end

    before do
      unless logs.connection.adapter_name.downcase == "postgresql"
        skip "PostgreSQL only: SQLite has one writer at a time, so a capture never waits on a row a flush holds"
      end
      RailsErrorDashboard.configuration.async_logging = false
    end

    def takes_a_group?(sql)
      table = Regexp.escape(logs.table_name)
      sql.match?(/\A(?:UPDATE|INSERT INTO) "#{table}"/) || sql.match?(/\ASELECT .*"#{table}".* FOR UPDATE/m)
    end

    it "waits for one chunk, not for the whole flush (hardening-1-0-rc2/REQ-116)" do
      described_class.call(entries: flushed, batch_id: "seed")
      first, last = flushed.minmax_by { |flushed_entry| hash_of(flushed_entry["opaque_identity"]) }
      group = logs.find_by!(error_hash: hash_of(first["opaque_identity"]))
      locked_last = logs.find_by!(error_hash: hash_of(last["opaque_identity"]))
      error = exceptions[flushed.index(first)]

      allow_any_instance_of(described_class).to receive(:reconcile_entry).and_wrap_original do |original, *args|
        sleep 0.002
        original.call(*args)
      end
      holding = Queue.new
      subscription = ActiveSupport::Notifications.subscribe("sql.active_record") do |*, payload|
        next unless Thread.current[:chunk_flush] && !payload[:exception] && takes_a_group?(payload[:sql])

        Thread.current[:chunk_flush] = false
        holding << true
      end
      flush = Thread.new do
        logs.connection_pool.with_connection do
          Thread.current[:chunk_flush] = true
          described_class.call(entries: flushed, batch_id: "while-capturing")
        end
      end
      raise "the flush never took a group" unless holding.pop(timeout: 20)

      captured = RailsErrorDashboard::Commands::LogError.call(error, {})
      last_when_captured = logs.where(id: locked_last.id).pick(:occurrence_count)

      expect(flush.join(30)&.value).to include(success: true, reconciled: 1_000)
      expect(captured&.id).to eq(group.id)
      expect(last_when_captured).to eq(1)
      expect(group.reload.occurrence_count).to eq(3)
      expect(locked_last.reload.occurrence_count).to eq(2)
    ensure
      ActiveSupport::Notifications.unsubscribe(subscription) if subscription
      flush&.kill&.join
    end
  end
end
