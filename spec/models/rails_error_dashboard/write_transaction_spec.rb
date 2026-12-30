# frozen_string_literal: true

require "rails_helper"

# hardening-1-0-rc2/REQ-130, T126. What ErrorLogsRecord.write_transaction does
# by itself; spec/commands/sqlite_busy_spec.rb has RED's writers meet another
# writer.
RSpec.describe "RailsErrorDashboard::ErrorLogsRecord.write_transaction" do
  sqlite = ActiveRecord::Base.connection_db_config.adapter.match?(/sqlite/)
  before_rails_8 = ActiveRecord.version < Gem::Version.new("8.0")

  let(:logs) { RailsErrorDashboard::ErrorLog }
  let(:applications) { RailsErrorDashboard::Application }

  def host_timeout = logs.connection.select_rows("PRAGMA busy_timeout").first.first

  def statements
    seen = []
    # Not what Rails asks about a table it hasn't seen yet.
    record = ->(*, payload) { seen << payload[:sql] unless payload[:name] == "SCHEMA" && payload[:sql].exclude?("busy_timeout") }
    ActiveSupport::Notifications.subscribed(record, "sql.active_record") { yield }
    seen
  end

  def elapsed
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    yield
    Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
  end

  # A refusal as Active Record hands it over: its own error, SQLite's the cause.
  def refuse(cause = SQLite3::BusyException)
    raise cause, "database is locked"
  rescue SQLite3::Exception
    raise ActiveRecord::StatementInvalid, "database is locked"
  end

  it "returns what the block returns, and undoes it all when the block raises (hardening-1-0-rc2/REQ-130)" do
    expect(logs.write_transaction { :stored }).to eq(:stored)
    expect(logs.write_transaction(single_statement: true) { 3 }).to eq(3)

    expect do
      logs.write_transaction(requires_new: true) { applications.create!(name: "undone") && raise(ArgumentError) }
    end.to raise_error(ArgumentError)
    expect(logs.write_transaction(requires_new: true) { applications.create!(name: "undone") && raise(ActiveRecord::Rollback) }).to be_nil
    expect(applications.count).to eq(0)
  end

  it "opens no transaction around a single statement (hardening-1-0-rc2/REQ-130)" do
    logs.connection.materialize_transactions
    ran = statements { logs.write_transaction(single_statement: true) { logs.where(id: 0).update_all(muted: true) } }

    expect(ran).to match([ /\AUPDATE/ ])
  end

  unless sqlite && before_rails_8
    it "is Rails' own transaction, and tries nothing again (hardening-1-0-rc2/REQ-130)" do
      logs.connection.materialize_transactions
      tries = 0
      ran = statements do
        expect { logs.write_transaction(requires_new: true) { applications.count && (tries += 1) && refuse } }
          .to raise_error(ActiveRecord::StatementInvalid)
      end

      expect(tries).to eq(1)
      expect(ran).to match([ /\ASAVEPOINT/, /\ASELECT COUNT/, /\AROLLBACK TO/ ])
    end
  end

  if sqlite && before_rails_8
    describe "on SQLite before Rails 8" do
      before { stub_const("RailsErrorDashboard::ErrorLogsRecord::WRITE_WAIT", 0.1) }

      it "runs a refused block again from its start, with nothing left of the first try (hardening-1-0-rc2/REQ-130)" do
        tries = 0
        stored = logs.write_transaction do
          tries += 1
          applications.create!(name: "once").tap { refuse if tries < 4 }
        end

        expect(tries).to eq(4)
        expect(applications.pluck(:id)).to eq([ stored.id ])
      end

      it "raises the refusal once its time is up, having slept between tries (hardening-1-0-rc2/REQ-130)" do
        tries = 0
        took = elapsed do
          expect { logs.write_transaction { tries += 1; refuse } }.to raise_error(ActiveRecord::StatementInvalid, /locked/)
        end

        expect(took).to be_between(0.1, 0.5)
        # 0.1 s of pauses that average 1 ms: not a busy loop.
        expect(tries).to be_between(3, 300)
      end

      it "gives everything in with_write_wait one limit, the outermost (hardening-1-0-rc2/REQ-130)" do
        took = elapsed do
          logs.with_write_wait(0.05) do
            logs.with_write_wait(5) do
              3.times { expect { logs.write_transaction { refuse } }.to raise_error(ActiveRecord::StatementInvalid) }
            end
          end
        end

        expect(took).to be_between(0.05, 0.09)
        # And the next one starts afresh.
        expect(elapsed { logs.write_transaction { refuse } rescue nil }).to be >= 0.1
      end

      it "starts the time at the first refusal, not before (hardening-1-0-rc2/REQ-130)" do
        tries = 0
        logs.with_write_wait(0.03) do
          sleep 0.05
          logs.write_transaction { (tries += 1) < 3 && refuse }
        end

        expect(tries).to eq(3)
      end

      it "tries nothing else again (hardening-1-0-rc2/REQ-130)" do
        [ -> { refuse(SQLite3::ConstraintException) },
          -> { raise ActiveRecord::StatementInvalid, "database is locked" },
          -> { raise ActiveRecord::Deadlocked, "deadlock detected" } ].each do |failure|
          tries = 0
          expect { logs.write_transaction { tries += 1; failure.call } }.to raise_error(ActiveRecord::StatementInvalid)
          expect(tries).to eq(1)
        end
      end

      it "doesn't run a block again inside a caller's transaction, nor touch its timeout (hardening-1-0-rc2/REQ-130)" do
        tries = 0
        timeout = nil
        logs.transaction do
          expect { logs.write_transaction { tries += 1; timeout = host_timeout; refuse } }
            .to raise_error(ActiveRecord::StatementInvalid)
        end

        expect(tries).to eq(1)
        expect(timeout).to eq(5000)
      end

      # The write is done: a second time would do it twice.
      it "doesn't run a block again once it has finished (hardening-1-0-rc2/REQ-130)" do
        tries = 0
        expect do
          logs.write_transaction do
            tries += 1
            logs.current_transaction.after_commit { refuse }
          end
        end.to raise_error(ActiveRecord::StatementInvalid)

        expect(tries).to eq(1)
      end

      describe "the host's busy timeout" do
        it "is 0 in the block, so SQLite never waits, and back before a commit callback runs (hardening-1-0-rc2/REQ-130)" do
          inside = after = nil
          logs.write_transaction do
            inside = host_timeout
            logs.current_transaction.after_commit { after = host_timeout }
          end

          expect([ inside, after, host_timeout ]).to eq([ 0, 5000, 5000 ])
        end

        it "is put back whatever ends the block (hardening-1-0-rc2/REQ-130)" do
          endings = {
            raised: -> { logs.write_transaction { raise ArgumentError } },
            refused: -> { logs.write_transaction { refuse } },
            rolled_back: -> { logs.write_transaction { raise ActiveRecord::Rollback } },
            left: -> { logs.write_transaction { throw :left } },
            single: -> { logs.write_transaction(single_statement: true) { refuse } }
          }
          timeouts = endings.transform_values do |ending|
            catch(:left) { ending.call rescue nil }
            host_timeout
          end

          expect(timeouts.values.uniq).to eq([ 5000 ])
        end

        # SQLite reports 0 for one, and can't give it back.
        it "is left alone when the host has a busy handler of its own (hardening-1-0-rc2/REQ-130)" do
          sqlite = logs.connection.raw_connection
          sqlite.busy_handler { false }
          allow(sqlite).to receive(:busy_timeout).and_call_original

          logs.write_transaction { logs.count }
          expect(sqlite).not_to have_received(:busy_timeout)
        ensure
          sqlite.busy_timeout(5000)
        end

        it "takes the connection out of the pool when it can't be put back (hardening-1-0-rc2/REQ-130)", :non_transactional do
          connection = logs.connection
          sqlite = connection.raw_connection
          allow(sqlite).to receive(:busy_timeout).and_call_original
          allow(sqlite).to receive(:busy_timeout).with(5000).and_raise(SQLite3::IOException, "disk I/O error")

          expect { logs.write_transaction { raise ArgumentError } }.to raise_error(ArgumentError)
          expect(logs.connection_pool.connections).not_to include(connection)
          expect(host_timeout).to eq(5000)
        end
      end
    end
  end
end
