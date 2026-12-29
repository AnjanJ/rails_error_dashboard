# frozen_string_literal: true

# hardening-1-0-rc2/REQ-117. Many error groups that all match one search, and
# the COUNT statements a block runs, for the capped-search-count specs.
module SearchMatches
  # Inserted in bulk: the specs need over a thousand rows, and a factory build
  # of each takes seconds. Row 1 is the newest, so in the list's default order
  # row N is the Nth.
  def create_search_matches(total, application:, word: "needle")
    now = Time.current.change(usec: 0)
    rows = (1..total).map do |number|
      seen = now - number.seconds
      { application_id: application.id, error_type: "SearchMatchError", message: "#{word} row-#{number}.",
        error_hash: format("search%010d", number), platform: "Web", resolved: false, occurrence_count: 1,
        occurred_at: seen, first_seen_at: seen, last_seen_at: seen, created_at: seen, updated_at: seen }
    end
    rows.each_slice(500) { |slice| RailsErrorDashboard::ErrorLog.insert_all!(slice) }
  end

  # [{ sql:, limit: }] for each COUNT over the error groups the block runs on
  # this thread that carries the search condition, or any when search is false.
  # The limit is a bind named "LIMIT", or in the text where the adapter doesn't
  # use prepared statements (MySQL).
  def group_counts(search: true)
    counts = []
    measuring = Thread.current
    recorder = lambda do |_name, _start, _finish, _id, payload|
      next unless Thread.current.equal?(measuring)

      sql = payload[:sql].to_s
      next unless sql.match?(/\A\s*SELECT COUNT\(/i) && sql.include?("rails_error_dashboard_error_logs")
      next if search && !sql.match?(/plainto_tsquery|LOWER\(message\)/)

      bind = Array(payload[:binds]).find { |candidate| candidate.respond_to?(:name) && candidate.name == "LIMIT" }
      limit = bind ? bind.value : sql[/\bLIMIT (\d+)/, 1]
      counts << { sql: sql, limit: limit && Integer(limit) }
    end
    ActiveSupport::Notifications.subscribed(recorder, "sql.active_record") { yield }
    counts
  end
end

RSpec.configure do |config|
  config.include SearchMatches, :search_matches
end
