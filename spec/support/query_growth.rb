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
  # What one measured block ran. `catalog_count` is how many of the statements
  # asked the database about its own tables, which Prosopite never records.
  class Measurement
    attr_reader :statements, :catalog_count, :n_plus_ones

    def initialize(statements, catalog_count, n_plus_ones)
      @statements = statements
      @catalog_count = catalog_count
      @n_plus_ones = n_plus_ones
    end

    def count
      statements.size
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
    catalog_count = 0
    recorder = lambda do |_name, _start, _finish, _id, payload|
      next if payload[:cached] || payload[:name] == "TRANSACTION"

      sql = payload[:sql].to_s
      next if sql.match?(TRANSACTION_CONTROL)

      statements << sql
      catalog_count += 1 if payload[:name] == "SCHEMA"
    end

    n_plus_ones = with_whole_call_stacks do
      ActiveSupport::Notifications.subscribed(recorder, "sql.active_record") do
        Prosopite.n_plus_one_queries { yield }
      end
    end

    Measurement.new(statements, catalog_count, n_plus_ones)
  end

  # ActiveRecord asks the database for a table's existence, columns and
  # primary key once per process and keeps the answers. Left alone, the first
  # measurement to touch a table includes those queries and a later one
  # doesn't, so two measurements of the same code differ by which examples
  # happened to run earlier: a spec that passes in the suite and fails alone.
  # Asked for here, before recording starts, every measurement begins equal.
  def prime_schema_cache
    Dir[File.join(GEM_ROOT, "app/models/rails_error_dashboard/*.rb")].each do |file|
      model = RailsErrorDashboard.const_get(File.basename(file, ".rb").camelize)
      next unless model < ActiveRecord::Base && !model.abstract_class?
      next unless model.table_exists?

      model.columns_hash
      model.primary_key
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
