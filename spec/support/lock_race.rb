# frozen_string_literal: true

# Two writers on two connections, brought to the moment where each holds a lock
# the other wants (hardening-1-0-rc2/REQ-110). For :non_transactional examples:
# the rows must be committed for the other connection to see them.
module LockRace
  WAIT = 15

  module_function

  # Runs `first` on its own connection until it has run a statement matching
  # `pausing_after`, starts `second` on another, and lets `first` go on once
  # `second` waits for a lock (or has finished). Returns both results.
  def between(first, second, pausing_after:)
    follower = nil
    led = while_paused(first, after: pausing_after) do
      follower = connected(&second)
      wait_until("the second writer never met the first") { !follower.alive? || waiting >= 1 }
    end
    [ led, finish(follower) ]
  ensure
    follower&.kill&.join
  end

  # Runs `writer` on its own connection until it has run the nth statement
  # matching `after`, runs the block here while it stands still, and lets it go
  # on. Returns the writer's result.
  def while_paused(writer, after:, nth: 1)
    paused = Queue.new
    go = Queue.new
    leader = nil
    seen = 0
    subscription = ActiveSupport::Notifications.subscribe("sql.active_record") do |*, payload|
      # A refused statement holds nothing.
      next if payload[:exception] || Thread.current != leader || !payload[:sql].match?(after)
      next unless (seen += 1) == nth

      paused << true
      go.pop(timeout: WAIT)
    end

    leader = connected { Thread.pass until leader; writer.call }
    raise "the first writer never ran #{after.inspect}" unless paused.pop(timeout: WAIT)

    yield
    go << true
    finish(leader)
  ensure
    ActiveSupport::Notifications.unsubscribe(subscription) if subscription
    leader&.kill&.join
  end

  # Runs the writers while this connection holds the row `held`: the first
  # until it waits for that row, then each of the others until it waits too, or
  # has finished. Then lets the row go, with whatever the block did to it. For
  # writers that take their rows in one statement, which nothing can pause.
  def behind(held, *writers)
    threads = []
    held.class.transaction do
      held.class.where(id: held.id).lock("FOR NO KEY UPDATE").pick(:id)
      writers.each do |writer|
        others = waiting
        threads << connected(&writer)
        wait_until("a writer neither waited nor finished") { waiting > others || (threads.size > 1 && !threads.last.alive?) }
      end
      yield if block_given?
    end
    threads.map { |thread| finish(thread) }
  ensure
    threads&.each(&:kill)&.each(&:join)
  end

  # Runs the block on another connection and returns once it has committed.
  def elsewhere(&block) = finish(connected(&block))

  def connected
    Thread.new do
      Thread.current.report_on_exception = false
      RailsErrorDashboard::ErrorLog.connection_pool.with_connection { yield }
    end
  end

  def finish(thread)
    thread.join(WAIT) || raise("a writer never finished")
    thread.value
  end

  # Connections waiting for a lock in this database. PostgreSQL shows a
  # transaction the activity as it first read it, so that is let go first.
  # MySQL shows every reader one copy, and makes a new one only when nobody has
  # read it for a tenth of a second.
  def waiting
    connection = RailsErrorDashboard::ErrorLog.connection
    if connection.adapter_name.match?(/mysql|trilogy/i)
      sleep 0.15
      return connection.select_value(<<~SQL).to_i
        SELECT COUNT(*) FROM information_schema.innodb_trx trx
        JOIN information_schema.processlist process ON process.id = trx.trx_mysql_thread_id
        WHERE process.db = DATABASE() AND trx.trx_state = 'LOCK WAIT'
      SQL
    end

    connection.execute("SELECT pg_stat_clear_snapshot()")
    connection.select_value(<<~SQL).to_i
      SELECT COUNT(*) FROM pg_stat_activity WHERE datname = current_database() AND wait_event_type = 'Lock'
    SQL
  end

  def wait_until(failure)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + WAIT
    until yield
      raise failure if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

      sleep 0.01
    end
  end
end
