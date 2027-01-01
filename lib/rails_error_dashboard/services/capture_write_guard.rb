# frozen_string_literal: true

module RailsErrorDashboard
  module Services
    # Keeps a capture's write apart from the host's own database state
    # (hardening-1-0-rc2, REQ-17 to REQ-20 and REQ-51 to REQ-53; spike S1,
    # .shipkit/research/host-conditions-spike.md). Commands::LogError uses its
    # three entry points while config.isolate_capture_writes is on:
    #
    # - defer: inside an open host transaction, a capture waits for it, and for
    #   every transaction around it, to end, committed or rolled back. A rollback
    #   can no longer take the capture with it. At most MAX_WAITING wait.
    # - allow_writes: the write runs in the writing role with writes allowed, so
    #   while_preventing_writes or a reading role no longer refuses it.
    # - lease: every connection checkout the thread makes during the step waits
    #   at most capture_connection_timeout, and the step holds one connection
    #   of RED's pool throughout. A pool run dry costs one short wait, not the
    #   pool's checkout_timeout, and a step that needs no connection (an
    #   enqueue to Redis) waits for none.
    #
    # send_host_begin and any_transaction_open? are used with
    # isolate_capture_writes off as well, and so are defer by the storm gate's
    # enqueues and lease by system health's queue counts.
    #
    # None of them raises an error of its own. Internal: not public API.
    class CaptureWriteGuard
      # Captures waiting on one thread's open transaction. Further ones are
      # dropped (REQ-52): each holds its exception and context until the
      # transaction ends.
      MAX_WAITING = 100

      # capture_connection_timeout's default, used if the setting isn't a
      # positive number (Configuration#validate! refuses that at boot).
      DEFAULT_TIMEOUT = 0.1

      BUDGET_KEY = :rails_error_dashboard_checkout_budget
      WAITING_KEY = :rails_error_dashboard_waiting_captures
      DROPPING_KEY = :rails_error_dashboard_dropping_captures

      # Caps the wait of any checkout made while a lease is running on this
      # thread (or fiber, under fiber isolation, as Rails keys its leases).
      # Outside a lease it reads one value and calls Rails' own checkout. It is
      # prepended the first time a lease runs.
      module CheckoutBudget
        def checkout(checkout_timeout = @checkout_timeout)
          budget = ActiveSupport::IsolatedExecutionState[BUDGET_KEY]
          return super unless budget

          super(checkout_timeout.is_a?(Numeric) && checkout_timeout < budget ? checkout_timeout : budget)
        end
      end

      # Tells the guard when one of the host's transactions has ended, committed
      # or rolled back, whatever its callbacks raised (REQ-52, REQ-76). It is
      # prepended to Rails' transaction manager the first time a capture, or a
      # storm gate's enqueue, waits.
      module TransactionEnd
        def commit_transaction(...)
          super
        ensure
          CaptureWriteGuard.transaction_ended
        end

        def rollback_transaction(...)
          super
        ensure
          CaptureWriteGuard.transaction_ended
        end
      end

      # One capture waiting for the host's transactions to end.
      class Waiter
        def initialize(block)
          @block = block
          @done = false
        end

        # Rails runs exactly one of the two when the transaction ends. When a
        # savepoint commits, it hands both to the transaction around it.
        def wait_for(transaction)
          resume = proc { CaptureWriteGuard.resume(self) }
          transaction.after_commit(&resume)
          transaction.after_rollback(&resume)
        end

        def run
          return if @done

          @done = true
          CaptureWriteGuard.waiting.delete(self)
          CaptureWriteGuard.as_reporter(@block)
        end
      end

      class << self
        # Whether the host has a transaction open on this thread's connection.
        # Checks out no connection. A transaction Rails opens joinable: false
        # (a test's) doesn't count, as Rails itself doesn't offer it callbacks.
        def transaction_open?
          !open_transaction.nil?
        end

        # Whether a statement on the host's connection, or on the connection of
        # one of the owners, would run inside an open transaction: any at all,
        # joinable: false ones too, as the database makes no difference between
        # them. On PostgreSQL a statement that fails there aborts the
        # transaction (hardening-1-0-rc2/REQ-179). Checks out no connection.
        # True when it can't tell.
        def any_transaction_open?(*owners)
          [ ActiveRecord::Base, *owners ].any? do |owner|
            owner.connection_pool.active_connection?&.transaction_open?
          end
        rescue StandardError => e
          RailsErrorDashboard::Logger.debug("Open transaction check failed (#{e.class})")
          true
        end

        # Sends the BEGIN of a host transaction that hasn't run a query yet.
        # Rails holds it back until the first one; RED is about to run that
        # one, with the host's trail set aside, and the BEGIN would be left off
        # the trail with it (hardening-1-0-rc2/REQ-121). Costs nothing with no
        # trail open, outside a transaction, or in one already in use.
        def send_host_begin
          return unless BreadcrumbCollector.open_trail && transaction_open?

          connection = ActiveRecord::Base.connection_pool.active_connection?
          BreadcrumbCollector.with_trail { connection.materialize_transactions } if connection
          nil
        rescue StandardError => e
          RailsErrorDashboard::Logger.debug("Could not send the host's BEGIN (#{e.class})")
          nil
        end

        # Runs the block now, or, inside an open host transaction, once it and
        # every transaction around it have ended (REQ-17, REQ-51). Returns the
        # block's value when it ran now, nil when it waits or was dropped. Run
        # now, its errors are the caller's; run later, inside the host's commit
        # or rollback, nothing it raises reaches the host.
        def defer(&block)
          transaction = open_transaction
          return yield unless transaction

          hold(block, transaction)
          nil
        end

        # Runs the block in the writing role with writes allowed (REQ-18). In a
        # reading role that sends the write to the writing database. The
        # block's errors are the caller's; if the role switch itself fails, the
        # block runs as it is.
        def allow_writes
          entered = false
          ActiveRecord::Base.connected_to(role: ActiveRecord.writing_role, prevent_writes: false) do
            entered = true
            yield
          end
        rescue StandardError => e
          raise if entered

          RailsErrorDashboard::Services::CaptureFailureLog.report("Services::CaptureWriteGuard.allow_writes", e) do
            "Capture could not switch to the writing role (#{e.class})"
          end
          yield
        end

        # Runs the block with every connection checkout on this thread waiting
        # at most capture_connection_timeout, holding one connection of
        # owner's pool throughout when an owner is given (REQ-20). Gives up,
        # returning nil without running the block, when that connection can't
        # be had in time. A checkout inside the block that runs out of time
        # raises ActiveRecord::ConnectionTimeoutError to the block's caller.
        def lease(owner = nil)
          install_checkout_budget
          state = ActiveSupport::IsolatedExecutionState
          outer = state[BUDGET_KEY]
          state[BUDGET_KEY] = connection_timeout
          begin
            pool = pool_of(owner)
            return yield unless pool

            held = false
            begin
              pool.with_connection(prevent_permanent_checkout: true) do
                held = true
                yield
              end
            rescue StandardError => e
              raise if held

              RailsErrorDashboard::Services::CaptureFailureLog.report("Services::CaptureWriteGuard.lease", e) do
                "Capture gave up: no database connection within #{connection_timeout}s (#{e.class})"
              end
              nil
            end
          ensure
            state[BUDGET_KEY] = outer
          end
        end

        # A waiting capture's transaction has ended. If one around it is still
        # open, it waits for that one too; otherwise it runs now. Called from
        # inside the host's commit or rollback, so nothing may escape.
        def resume(waiter)
          transaction = open_transaction
          transaction ? waiter.wait_for(transaction) : waiter.run
        rescue StandardError, ScriptError => e
          RailsErrorDashboard::Services::CaptureFailureLog.report("Services::CaptureWriteGuard.resume", e) do
            "Capture after the host's transaction failed (#{e.class})"
          end
          nil
        end

        # Captures waiting on this thread. A waiter whose transaction never ran
        # its callbacks (a host after_commit callback raised first) is lost;
        # transaction_ended forgets it, where a counter would stay full and
        # drop every later capture on the thread. Keys are weak, so a lost
        # waiter is collected even if the forgetting never happens.
        def waiting
          ActiveSupport::IsolatedExecutionState[WAITING_KEY] ||= ObjectSpace::WeakMap.new
        end

        # One of the host's transactions has ended. With none left open on the
        # thread for a capture to wait on, every waiter has run or is lost:
        # forget them (REQ-76). A savepoint that committed hands its waiters to
        # the transaction around it, which is still open, so they still count.
        # Runs in an ensure around Rails' commit and rollback: nothing escapes.
        def transaction_ended
          state = ActiveSupport::IsolatedExecutionState
          waiting = state[WAITING_KEY]
          return if waiting.nil? || waiting.size.zero?
          return if transaction_open?

          state[WAITING_KEY] = nil
        rescue StandardError, ScriptError
          nil
        end

        # Runs a capture that waited as ErrorReporter runs one: with RED's
        # recursion guard set, so a failure inside it isn't captured again, and
        # with the host's trail set aside, as LogError.call runs one.
        def as_reporter(block)
          was = Thread.current[:rails_error_dashboard_logging]
          Thread.current[:rails_error_dashboard_logging] = true
          BreadcrumbCollector.without_trail { block.call }
        ensure
          Thread.current[:rails_error_dashboard_logging] = was
        end

        # Seconds a capture in the host's request waits for a connection, and
        # for SQLite's write lock before Rails 8 (LogError#call).
        def connection_timeout
          value = RailsErrorDashboard.configuration.capture_connection_timeout
          value.is_a?(Numeric) && value.positive? ? value : DEFAULT_TIMEOUT
        end

        private

        def open_transaction
          transaction = ActiveRecord::Base.current_transaction
          transaction if transaction.open?
        rescue StandardError => e
          RailsErrorDashboard::Logger.debug("Transaction check failed (#{e.class})")
          nil
        end

        def hold(block, transaction)
          state = ActiveSupport::IsolatedExecutionState
          pending = waiting
          if pending.size >= MAX_WAITING
            unless state[DROPPING_KEY]
              state[DROPPING_KEY] = true
              RailsErrorDashboard::Services::CaptureFailureLog.report("Services::CaptureWriteGuard.hold", "#{MAX_WAITING} captures already waiting") do
                "#{MAX_WAITING} captures already wait for the host's transaction to end; dropping further ones"
              end
            end
            return
          end

          install_transaction_end
          state[DROPPING_KEY] = nil
          waiter = Waiter.new(block)
          pending[waiter] = true
          begin
            waiter.wait_for(transaction)
          rescue StandardError => e
            # Rails refused the wait. Write now, as rc.1 did; a callback that
            # was registered finds the waiter done.
            RailsErrorDashboard::Logger.debug("Could not wait for the host's transaction (#{e.class})")
            waiter.run
          end
        end

        def pool_of(owner)
          owner&.connection_pool
        rescue StandardError => e
          RailsErrorDashboard::Logger.debug("No connection pool for #{owner} (#{e.class})")
          nil
        end

        def install_checkout_budget
          return if @checkout_budget_installed

          ActiveRecord::ConnectionAdapters::ConnectionPool.prepend(CheckoutBudget)
          @checkout_budget_installed = true
        end

        # A Rails without these methods keeps the weak keys alone.
        def install_transaction_end
          return if @transaction_end_installed

          manager = ActiveRecord::ConnectionAdapters::TransactionManager
          if manager.method_defined?(:commit_transaction) && manager.method_defined?(:rollback_transaction)
            manager.prepend(TransactionEnd)
          end
          @transaction_end_installed = true
        end
      end
    end
  end
end
