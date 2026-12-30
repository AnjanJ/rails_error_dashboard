# frozen_string_literal: true

# Notes, for each error row this process inserts, whether RED's
# AsyncErrorLoggingJob was running on the thread that inserted it. The
# integration tests read it at /test/capture_writers, so "async" is proven by
# who wrote the rows, not by the setting (hardening-1-0-rc2/REQ-144).
module CaptureWriters
  ROWS = Queue.new

  # A subscriber with start and finish is told when a job begins and ends, on
  # the job's own thread.
  class JobWatcher
    def start(_name, _id, payload)
      Thread.current[:capture_job] = true if capture_job?(payload)
    end

    def finish(_name, _id, payload)
      Thread.current[:capture_job] = nil if capture_job?(payload)
    end

    private

    def capture_job?(payload) = payload[:job].class.name == "RailsErrorDashboard::AsyncErrorLoggingJob"
  end

  def self.note(error_log)
    ROWS << { id: error_log.id, error_type: error_log.error_type, writer: Thread.current[:capture_job] ? "job" : "request" }
  end

  # The noted rows that are in the database.
  def self.stored
    rows = Array.new(ROWS.size) { ROWS.pop }
    rows.each { |row| ROWS << row }
    ids = RailsErrorDashboard::ErrorLog.where(id: rows.pluck(:id)).ids
    rows.select { |row| ids.include?(row[:id]) }
  end
end

ActiveSupport::Notifications.subscribe("perform.active_job", CaptureWriters::JobWatcher.new)
Rails.application.config.to_prepare do
  RailsErrorDashboard::ErrorLog.after_create { CaptureWriters.note(self) }
end
