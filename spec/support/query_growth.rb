# frozen_string_literal: true

# hardening-1-0-rc2/REQ-95, REQ-96, REQ-98. Measures ONE operation (a request,
# a job, a flush) so a spec can require two things of it:
#
#   1. the statements it runs don't grow with the data: the same operation at
#      two data sizes runs the same number of each statement shape;
#   2. it gives a host's N+1 detector nothing to report: Prosopite's own
#      assertion, scanning only the block.
#
# Both are needed. Prosopite records SELECTs only and skips catalog queries, so
# a write or a `table_exists?` per row is invisible to it; a count at two sizes
# sees those. A count at two sizes cannot see a statement repeated a FIXED
# number of times from one call site, which still raises in a host that runs
# Prosopite in raise mode; Prosopite sees that.
module QueryGrowth
  # What one measured block ran. `catalog` is the statements that asked the
  # database about its own tables, which Prosopite never records.
  class Measurement
    attr_reader :statements, :catalog, :lookups, :n_plus_ones

    # `lookups` is what the block ASKED the database, as opposed to what it
    # wrote: its SELECTs and its catalog queries, each as often as it ran. A
    # job that works through N entries may write once for each, where the code
    # says why; what it asks must not grow with N (hardening-1-0-rc2/REQ-98).
    def initialize(statements, catalog, lookups, n_plus_ones)
      @statements = statements
      @catalog = catalog
      @lookups = lookups
      @n_plus_ones = n_plus_ones
    end

    def count
      statements.size
    end

    def catalog_count
      catalog.size
    end

    # { lookup shape => times it ran }
    def lookups_by_shape
      @lookups_by_shape ||= lookups.map { |sql| QueryGrowth.shape(sql) }.tally
    end

    # { statement shape => times it ran }
    def shapes
      @shapes ||= statements.map { |sql| QueryGrowth.shape(sql) }.tally
    end
  end

  # BEGIN, COMMIT and savepoints differ by adapter and by how the example is
  # wrapped, and say nothing about the code under test.
  TRANSACTION_CONTROL = /\A\s*(BEGIN|COMMIT|ROLLBACK|SAVEPOINT|RELEASE)/i

  GEM_ROOT = File.expand_path("../..", __dir__)

  module_function

  # Every statement the block sends to the database, catalog queries included.
  # Query-cache hits are not round trips, so they are left out, as Prosopite
  # leaves them out.
  def measure
    require "prosopite"
    prime_schema_cache

    statements = []
    catalog = []
    lookups = []
    # A subscriber hears every thread's statements, and is called on the thread
    # that ran each one. Only the measuring thread's are the block's: Prosopite
    # scans that thread alone, and Rails 8.1's pool reaper reconnects idle
    # connections on its own thread every 20 seconds, which on PostgreSQL is
    # nine statements (hardening-1-0-rc2/REQ-106).
    measuring = Thread.current
    recorder = lambda do |_name, _start, _finish, _id, payload|
      next unless Thread.current.equal?(measuring)
      next if payload[:cached] || payload[:name] == "TRANSACTION"

      sql = payload[:sql].to_s
      next if sql.match?(TRANSACTION_CONTROL)

      statements << sql
      catalog << sql if payload[:name] == "SCHEMA"
      lookups << sql if payload[:name] == "SCHEMA" || sql.match?(/\A\s*SELECT\b/i)
    end

    # The recorder listens inside Prosopite's scan, not around it: only the
    # block's own statements are recorded. Around it, the recorder also heard
    # what Prosopite asks the database while it builds a report (it inspects
    # the models, once per process), so the first measurement in a process to
    # have something for Prosopite ran one statement more than the same code
    # measured later.
    n_plus_ones = with_whole_call_stacks do
      Prosopite.n_plus_one_queries do
        ActiveSupport::Notifications.subscribed(recorder, "sql.active_record") { yield }
      end
    end

    Measurement.new(statements, catalog, lookups, n_plus_ones)
  end

  # ActiveRecord asks the database for a table's existence, columns, indexes
  # (for an upsert), primary key and attribute names once per process and keeps
  # the answers. Left alone, the first
  # measurement to touch a table includes those queries and a later one
  # doesn't, so two measurements of the same code differ by which examples
  # happened to run earlier: a spec that passes in the suite and fails alone.
  # Asked for here, before recording starts, every measurement begins equal.
  def prime_schema_cache
    Dir[File.join(GEM_ROOT, "app/models/rails_error_dashboard/*.rb")].each do |file|
      model = RailsErrorDashboard.const_get(File.basename(file, ".rb").camelize)
      next unless model < ActiveRecord::Base && !model.abstract_class?
      next unless model.table_exists?

      # The model's and the connection's: a model keeps its columns and its
      # primary key when a migration spec empties the schema cache, and an
      # upsert asks the cache (on Rails 7.2 for the columns too: PRAGMA
      # table_xinfo and the table's sql, seed 19037).
      model.columns_hash
      model.connection.schema_cache.columns_hash(model.table_name)
      model.primary_key
      model.connection.schema_cache.primary_keys(model.table_name)
      model.connection.schema_cache.indexes(model.table_name)
      # The first record a process builds of a model defines its attribute
      # methods, which asks whether the table exists. EventCount answers that
      # from the database every time, on purpose, so it shows as a query.
      model.attribute_names
      model.define_attribute_methods
      # Kept on each connection: PostgreSQL is asked for its longest identifier
      # (SHOW max_identifier_length) at the connection's first column alias,
      # which a grouped query makes.
      model.connection.table_alias_length
    end
  end

  # A statement with its values taken out, so the same query with other ids,
  # dates or list lengths is one shape. A list of one value too: ActiveRecord
  # writes `x = 1` for it and `x IN (1, 2)` for two, and `x != 1` where two
  # values give `x NOT IN (1, 2)`.
  def shape(sql)
    sql.gsub(/'(?:[^']|'')*'/, "?")
       .gsub(/\$\d+/, "?")
       .gsub(/\b\d+(?:\.\d+)?\b/, "?")
       .gsub(/\((?:\s*\?\s*,)+\s*\?\s*\)/, "(?)")
       .gsub(" NOT IN (?)", " != ?")
       .gsub(" IN (?)", " = ?")
       .squish
  end

  # The shapes that ran a different number of times in the two measurements,
  # one line each, for a failure message. Empty when nothing grew.
  def difference(small, large)
    (small.shapes.keys | large.shapes.keys).filter_map do |shape|
      before = small.shapes.fetch(shape, 0)
      after = large.shapes.fetch(shape, 0)
      "#{before} -> #{after}  #{shape.truncate(220)}" unless before == after
    end
  end

  # The same comparison for the lookups alone: the SELECTs and catalog queries
  # that ran a different number of times. For a job or a flush, whose writes
  # may be one per entry.
  def lookup_difference(small, large)
    lookup_changes(small, large).map { |shape, (before, after)| "#{before} -> #{after}  #{shape.truncate(220)}" }
  end

  # { shape => [times in small, times in large] } for the lookups that ran a
  # different number of times: for an example that allows one lookup to grow
  # and has to say which.
  def lookup_changes(small, large)
    before = small.lookups_by_shape
    after = large.lookups_by_shape
    (before.keys | after.keys).filter_map do |shape|
      [ shape, [ before.fetch(shape, 0), after.fetch(shape, 0) ] ] unless before[shape] == after[shape]
    end.to_h
  end

  # What Prosopite would report for the measured block, one line per N+1 with
  # the gem's own frames. Empty when it has nothing to report.
  def n_plus_one_report(measurement)
    measurement.n_plus_ones.map do |notification|
      queries = notification[:queries]
      frames = gem_frames(notification[:call_stack]).first(3).join(" < ")
      "#{queries.size}x #{shape(queries.first.to_s).truncate(180)}\n    at #{frames}"
    end
  end

  def gem_frames(call_stack)
    Array(call_stack).map(&:to_s)
                     .select { |frame| frame.start_with?(GEM_ROOT) && !frame.start_with?("#{GEM_ROOT}/spec/") }
                     .map { |frame| frame.delete_prefix("#{GEM_ROOT}/").sub(/:in .*\z/, "") }
  end

  # Rails' backtrace cleaner drops an engine's frames, which would leave every
  # report without the line that ran the query. Only for the scan: the setting
  # is global, and nothing else in the suite should see it changed.
  def with_whole_call_stacks
    previous = Prosopite.backtrace_cleaner
    Prosopite.backtrace_cleaner = ActiveSupport::BacktraceCleaner.new
    yield
  ensure
    Prosopite.backtrace_cleaner = previous
  end
end
