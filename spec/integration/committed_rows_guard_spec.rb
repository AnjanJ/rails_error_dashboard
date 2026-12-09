# frozen_string_literal: true

require "rails_helper"

# The guard database_cleaner.rb runs around every example inside the cleaner's
# transaction (spec/support/committed_rows_guard.rb). These examples commit
# rows on purpose, so the group is :non_transactional and drives the guard
# itself, the way database_cleaner.rb does.
RSpec.describe "Committed RED rows around a transactional example (hardening-1-0-rc2/REQ-90)", :non_transactional do
  self.use_transactional_tests = false

  let(:applications) { RailsErrorDashboard::Application.table_name }

  def transactional_example(&block)
    CommittedRowsGuard.around("the probe example") { DatabaseCleaner.cleaning(&block) }
  end

  it "names a RED table holding a committed row, and none once it is gone (hardening-1-0-rc2/REQ-90)" do
    expect(CommittedRowsGuard.committed).to eq([])

    RailsErrorDashboard::Application.create!(name: "Committed probe")
    expect(CommittedRowsGuard.committed).to eq([ applications ])

    RailsErrorDashboard::Application.delete_all
    expect(CommittedRowsGuard.committed).to eq([])
  end

  it "lets an example whose rows roll back pass (hardening-1-0-rc2/REQ-90)" do
    expect {
      transactional_example { RailsErrorDashboard::Application.create!(name: "Rolled back") }
    }.not_to raise_error

    expect(CommittedRowsGuard.committed).to eq([])
  end

  it "fails the example that starts with rows another one committed, and deletes them (hardening-1-0-rc2/REQ-90)" do
    RailsErrorDashboard::Application.create!(name: "Left behind")

    expect { transactional_example { nil } }
      .to raise_error(CommittedRowsGuard::Leak, /before it started.*#{applications}/)
    expect(CommittedRowsGuard.committed).to eq([])
  end

  # What 8ccdc73b did: DDL inside the cleaner's transaction. SQLite and
  # PostgreSQL roll it back with the rows; MySQL commits it, and the rows
  # before it with it.
  it "fails an example whose DDL commits its rows, on MySQL (hardening-1-0-rc2/REQ-90)" do
    commit_by_ddl = -> {
      transactional_example do
        RailsErrorDashboard::Application.create!(name: "Dummy")
        connection = ActiveRecord::Base.lease_connection
        connection.execute("CREATE TABLE red_guard_probe (id INTEGER)")
        connection.execute("DROP TABLE red_guard_probe")
      end
    }

    if ActiveRecord::Base.lease_connection.adapter_name.match?(/mysql|trilogy/i)
      expect(&commit_by_ddl).to raise_error(CommittedRowsGuard::Leak, /after it ended.*#{applications}/)
    else
      expect(&commit_by_ddl).not_to raise_error
    end
    expect(CommittedRowsGuard.committed).to eq([])
  end

  it "reports the leak of an example that also fails on its own, with that failure as its cause (hardening-1-0-rc2/REQ-90)" do
    fail_after_ddl = -> {
      transactional_example do
        RailsErrorDashboard::Application.create!(name: "Dummy")
        ActiveRecord::Base.lease_connection.execute("CREATE TABLE red_guard_probe (id INTEGER)")
        ActiveRecord::Base.lease_connection.execute("DROP TABLE red_guard_probe")
        raise "the example's own failure"
      end
    }

    if ActiveRecord::Base.lease_connection.adapter_name.match?(/mysql|trilogy/i)
      expect(&fail_after_ddl).to raise_error(CommittedRowsGuard::Leak, /#{applications}/) { |leak|
        expect(leak.cause.message).to eq("the example's own failure")
      }
    else
      expect(&fail_after_ddl).to raise_error(RuntimeError, "the example's own failure")
    end
    expect(CommittedRowsGuard.committed).to eq([])
  end
end

# An ordinary example: database_cleaner.rb runs it inside the guard.
RSpec.describe "An example inside the cleaner's transaction (hardening-1-0-rc2/REQ-90)" do
  it "runs between the guard's two checks (hardening-1-0-rc2/REQ-90)" do
    expect(caller).to include(a_string_matching(%r{spec/support/committed_rows_guard\.rb:\d+:in .*around}))
  end
end
