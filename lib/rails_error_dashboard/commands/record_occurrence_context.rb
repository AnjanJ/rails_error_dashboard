# frozen_string_literal: true

module RailsErrorDashboard
  module Commands
    # Keeps one occurrence's moment-of-failure context, then trims the error's
    # stored contexts to the newest config.occurrence_context_limit.
    #
    # The values are the JSON strings LogError has just written to the error
    # row (breadcrumbs, system health, local and instance variables), so an
    # occurrence holds exactly what the row would, filtered the same way. A
    # capture with none of them (a storm-protection :lite capture, or every
    # feature off) stores nothing.
    #
    # Runs inside the capture, in the transaction that stores the occurrence, so
    # a delete of the error sees both or neither and can't leave the context
    # behind (hardening-1-0-rc2/REQ-136). The context has a savepoint of its
    # own, and what goes wrong with it is reported here: the occurrence is stored
    # without it. Only a deadlock raises: it can end the whole transaction, with
    # the occurrence in it (MySQL), so the caller has to write that again.
    class RecordOccurrenceContext
      PIECES = %i[breadcrumbs system_health local_variables instance_variables].freeze

      # @param occurrence [ErrorOccurrence] the occurrence just created
      # @param attributes [Hash] the attributes LogError wrote to the error row
      def self.call(occurrence, attributes)
        new(occurrence, attributes).call
      end

      def initialize(occurrence, attributes)
        @occurrence = occurrence
        @attributes = attributes
      end

      def call
        return if RailsErrorDashboard.configuration.occurrence_context_limit.to_i <= 0

        values = PIECES.index_with { |piece| @attributes[piece].presence }.compact
        return if values.empty?

        store(values)
      rescue => e
        report(e)
        raise if e.is_a?(ActiveRecord::Deadlocked)

        nil
      end

      private

      def store(values)
        ErrorOccurrenceContext.write_transaction(requires_new: true) do
          # An app that updated the gem but has not migrated yet
          next unless ErrorOccurrenceContext.table_exists?

          # The block runs before the row is validated, and hands it the
          # occurrence in hand and the error that occurrence holds: `belongs_to`
          # otherwise reads both rows again for every context stored
          # (hardening-1-0-rc2/REQ-99). A capture's occurrence was built with
          # its error; one built from an id reads it here, once, as validating
          # it did.
          ErrorOccurrenceContext.create!(
            values.merge(error_occurrence_id: @occurrence.id, error_log_id: @occurrence.error_log_id, created_at: Time.current)
          ) do |context|
            context.error_occurrence = @occurrence
            error = @occurrence.error_log
            context.error_log = error if error
          end
        end || return

        # After the commit, so the capture holds no other occurrence's context
        # while it waits for anything. At once where there is no transaction.
        ErrorOccurrenceContext.current_transaction.after_commit { trim }
      end

      # Everything past the newest occurrence_context_limit, normally the one
      # the insert pushed out
      def trim
        stale = ErrorOccurrenceContext.where(error_log_id: @occurrence.error_log_id)
          .order(id: :desc).offset(RailsErrorDashboard.configuration.occurrence_context_limit.to_i).pluck(:id)
        return if stale.empty?

        ErrorOccurrenceContext.write_transaction(single_statement: true) do
          ErrorOccurrenceContext.where(id: stale).delete_all
        end
      rescue => e
        report(e)
      end

      def report(error)
        RailsErrorDashboard::Services::CaptureFailureLog.report("Commands::RecordOccurrenceContext#call", error) do
          "Failed to record occurrence context: #{error.class}: #{error.message}"
        end
      end
    end
  end
end
