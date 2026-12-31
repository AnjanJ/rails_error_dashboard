# frozen_string_literal: true

module RailsErrorDashboard
  module Commands
    # Adds buffered counts to counter rows: the hourly Rack::Attack and
    # swallowed-exception buckets, and the missing-translation rows. Used by
    # the three flush commands, each of which works through a snapshot of many
    # keys.
    #
    # Two things the flushes got wrong one key at a time
    # (hardening-1-0-rc2/REQ-98, REQ-101):
    #
    #   - They looked every key's row up on its own. The rows a snapshot can
    #     touch are read here ONCE, when the flush starts.
    #   - Two of them read a row's count, added to it in Ruby and saved the
    #     result, so a second flush of the same key landing in between was
    #     overwritten; and when the second flush created the row first, the
    #     first one's insert failed and its count was dropped. Here a count is
    #     always added by the database (`count = count + ?`), to the row's id,
    #     and an insert that loses the race adds to the row that won it.
    #
    # The add goes to ONE row, by id. The tables' unique indexes hold nullable
    # columns (application_id, and discriminator, path or rescue_location), and
    # a NULL lets two first inserts of the same key through on every database,
    # so two rows for one key can exist. Adding by the key's columns would add
    # to both. The readers sum such rows; they must each be counted once.
    #
    # @example
    #   rows = CounterRows.new(RackAttackEvent.where(period_hour: hour, application_id: id, rule: rules),
    #                          key: %i[rule match_type discriminator path])
    #   rows.add({ rule: "login", match_type: "throttle", discriminator: "1.2.3.4", path: "/login",
    #              period_hour: hour, application_id: id },
    #            { event_count: 3 }, touch: { last_seen_at: now, updated_at: now })
    class CounterRows
      # @param scope [ActiveRecord::Relation] the rows this flush can touch,
      #   read once here. It need not be exact: rows outside the snapshot are
      #   never looked up.
      # @param key [Array<Symbol>] the columns that tell one row of the scope
      #   from another. The columns every row of the scope shares (the hour,
      #   the application) are left out.
      def initialize(scope, key:)
        @model = scope.klass
        @key = key
        @rows = {}
        # Lowest id first, so a key stored twice always resolves to the same row.
        scope.order(:id).each { |row| @rows[key.map { |column| row[column] }] ||= row }
      end

      # Adds +counts+ to the row with this identity, creating the row when
      # there is none.
      #
      # @param identity [Hash] every column of the row's identity => value
      # @param counts [Hash] counter column => how much to add
      # @param touch [Hash] column => value, set on every write
      # @param fill [Hash] column => value, kept from the first write that has
      #   one: set on create, and later only while the row's own is blank
      # @param create [Hash] column => value, set only when the row is created
      def add(identity, counts, touch: {}, fill: {}, create: {})
        key = identity.values_at(*@key)
        row = @rows[key]
        return increment(row, counts, touch, fill) if row

        @rows[key] = insert(identity, counts, touch, fill, create)
      rescue ActiveRecord::RecordNotUnique
        # Another flush created the row between this one's read and its insert.
        # The row exists now, so add to it. Found through the database, by its
        # own rules of equality: MySQL holds one row for two spellings that
        # differ only by case, which is also how a key this flush didn't find
        # in its own read can turn out to have a row.
        row = @model.where(identity).order(:id).first
        raise unless row

        @rows[key] = row
        increment(row, counts, touch, fill)
      end

      private

      def increment(row, counts, touch, fill)
        assignments = counts.keys.map { |column| "#{column} = COALESCE(#{column}, 0) + ?" }
        values = counts.values

        fill.each do |column, value|
          next if value.nil? || row[column].present?

          assignments << "#{column} = ?"
          values << value
          row[column] = value # so a later key of this flush doesn't fill it again
        end
        touch.each do |column, value|
          assignments << "#{column} = ?"
          values << value
        end

        @model.write_transaction(single_statement: true) do
          @model.where(id: row.id).update_all([ assignments.join(", "), *values ])
        end
        row
      end

      # requires_new: a failed INSERT aborts its transaction on PostgreSQL,
      # which would take a caller's surrounding transaction with it.
      def insert(identity, counts, touch, fill, create)
        @model.write_transaction(requires_new: true) do
          @model.create!(identity.merge(counts, fill.compact, touch, create))
        end
      end
    end
  end
end
