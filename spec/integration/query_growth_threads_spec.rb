# frozen_string_literal: true

require "rails_helper"

# hardening-1-0-rc2/REQ-106. QueryGrowth.measure counts what ONE block sends to
# the database. ActiveSupport::Notifications tells every subscriber about every
# thread's statements, so a measurement also heard other threads. Rails 8.1's
# pool reaper wakes every 20 seconds and reconnects each idle connection that
# was disconnected or left unverified by a failed query; on PostgreSQL that is
# nine statements (the SETs, SHOW search_path, the pg_type loads). When a tick
# fell inside one measurement of a pair, the pair differed: "Error page, one
# occurrence" on main, run 52339086414 (008d92e1, seed 13009), which passed
# with the same seed on another machine.
RSpec.describe "QueryGrowth.measure and other threads" do
  # A pool of its own on the same database, as host_conditions_spec's reading
  # role is: the example's own pool is pinned to its connection, so it never
  # has an idle one.
  around do |example|
    primary = ActiveRecord::Base.connection_db_config
    config = ActiveRecord::DatabaseConfigurations::HashConfig.new(primary.env_name, "query_growth_other", primary.configuration_hash)
    @other_pool = ActiveRecord::Base.connection_handler.establish_connection(config, owner_name: "QueryGrowthOther", role: :query_growth_other)
    example.run
  ensure
    ActiveRecord::Base.connection_handler.remove_connection_pool("QueryGrowthOther", role: :query_growth_other)
  end

  # An idle connection in that pool that was connected and is not now: what
  # the reaper reconnects.
  def leave_an_idle_connection_to_reconnect
    Thread.new do
      connection = @other_pool.checkout
      connection.select_value("SELECT 1")
      connection.disconnect!
      @other_pool.checkin(connection)
    end.join
  end

  it "counts what the block runs, not what another thread runs meanwhile" do
    leave_an_idle_connection_to_reconnect
    other_thread_ran = []
    heard = ->(*, payload) { other_thread_ran << payload[:sql] if Thread.current[:query_growth_other] }

    run = ActiveSupport::Notifications.subscribed(heard, "sql.active_record") do
      QueryGrowth.measure do
        ActiveRecord::Base.connection.select_value("SELECT 7 AS own_statement")
        # Reconnects the idle connection on another thread, as Rails 8.1's
        # reaper does with ConnectionPool#preconnect (which Rails 7.2 and 8.0
        # don't have): its setup statements on PostgreSQL and MySQL, none on
        # SQLite. Then one statement of its own, on every adapter.
        Thread.new do
          Thread.current[:query_growth_other] = true
          @other_pool.with_connection { |connection| connection.select_value("SELECT 9 AS other_thread") }
        end.join
      end
    end

    expect(other_thread_ran).to include("SELECT 9 AS other_thread")
    expect(run.statements).to eq([ "SELECT 7 AS own_statement" ])
  end

  it "counts what the block runs through a pool of its own" do
    @other_pool.with_connection { |connection| connection.select_value("SELECT 1") } # connected before, as a host's pool is
    run = QueryGrowth.measure do
      @other_pool.with_connection { |connection| connection.select_value("SELECT 8 AS own_statement") }
    end

    expect(run.statements).to eq([ "SELECT 8 AS own_statement" ])
  end
end
