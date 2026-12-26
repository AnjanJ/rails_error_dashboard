# frozen_string_literal: true

# Run by spec/integration/host_load_defaults_spec.rb, in a process of its own:
#
#   ruby spec/fixtures/host_load_defaults_probe.rb old|new
#
# Boots the dummy app as a host has it under `load_defaults` below 7.1 ("old":
# `belongs_to_required_validates_foreign_key` true) or under current defaults
# ("new"), runs RED's ordinary operations against an in-memory database, and
# prints, as one line of JSON, the tables each operation read and how often.
#
# A process of its own because Rails picks a `belongs_to`'s validation when
# the model is defined, from a setting an app fixes at boot.
mode = ARGV.fetch(0)
root = File.expand_path("../..", __dir__)
ENV["RAILS_ENV"] = "test"
ENV["DATABASE_URL"] = "sqlite3::memory:"

require File.join(root, "spec/dummy/config/application.rb")
Dummy::Application.config.active_record.belongs_to_required_validates_foreign_key = true if mode == "old"
require File.join(root, "spec/dummy/config/environment.rb")
require "json"

ActiveRecord::Schema.verbose = false
ActiveRecord::Migration.verbose = false
load File.join(root, "spec/dummy/db/schema.rb")

red = RailsErrorDashboard
config = red.configuration
config.async_logging = false
config.sampling_rate = 1.0
config.enable_system_health = true

def boom(name)
  raise ArgumentError, "defaults #{name}"
rescue => e
  e.set_backtrace([ "#{Rails.root}/app/models/#{name}.rb:1:in 'call'" ])
  e
end

# { table => SELECTs } for a block.
def reads
  seen = []
  counter = lambda do |*, payload|
    next if payload[:cached] || %w[SCHEMA TRANSACTION].include?(payload[:name])

    seen << payload[:sql][/FROM "?(?:rails_error_dashboard_)?(\w+)/, 1] if payload[:sql].match?(/\A\s*SELECT/i)
  end
  ActiveSupport::Notifications.subscribed(counter, "sql.active_record") { yield }
  seen.tally.sort.to_h
end

capture = red::Commands::LogError
capture.call(boom("warm_up"), {})
application = red::Application.first
errors = lambda do |count, tag|
  Array.new(count) do |index|
    red::ErrorLog.create!(application: application, error_type: "Probe#{tag}#{index}", message: "probe #{tag} #{index}",
                          occurred_at: Time.current, error_hash: "probe-#{tag}-#{index}").id
  end
end

result = {
  "mode" => mode,
  # What a host's own models get from this setting, to show which boot this is.
  "validates_foreign_key" => ActiveRecord.belongs_to_required_validates_foreign_key
}
result["a new error"] = reads { capture.call(boom("fresh"), {}) }
result["a recurring error"] = reads { capture.call(boom("fresh"), {}) }
ids = errors.call(5, "Resolve")
result["batch resolve of 5"] = reads { red::Commands::BatchResolveErrors.call(ids, resolved_by_name: "Ada") }
ids = errors.call(5, "Mute")
result["batch mute of 5, with a reason"] = reads { red::Commands::BatchMuteErrors.call(ids, muted_by: "Ada", reason: "noise") }
result["batch unmute of 5"] = reads { red::Commands::BatchUnmuteErrors.call(ids) }
one = errors.call(1, "One").first
result["resolve one error"] = reads { red::Commands::ResolveError.call(one, resolved_by_name: "Ada") }
other = errors.call(1, "Other").first
result["comment on one error"] = reads { red::Commands::AddErrorComment.call(other, author_name: "Ada", body: "seen") }
result["snooze one error"] = reads { red::Commands::SnoozeError.call(other, hours: 2) }
now = Time.current.iso8601
entries = Array.new(3) do |index|
  { "error_class" => "ProbeStorm#{index}", "message" => "storm #{index}", "first_app_frame" => "app/models/storm#{index}.rb",
    "controller_name" => "c", "action_name" => "a", "count" => 2, "first_seen_at" => now, "last_seen_at" => now }
end
red::Commands::FlushStormCounts.call(entries: entries)
red::ErrorLog.where("error_type LIKE ?", "ProbeStorm%").update_all(status: "resolved", resolved: true, resolved_at: Time.current)
result["a storm flush reopening 3 groups"] = reads { red::Commands::FlushStormCounts.call(entries: entries, batch_id: "again") }
result["reopened"] = red::ErrorLog.where("error_type LIKE ?", "ProbeStorm%").where(status: "new").count
result["resolved"] = red::ErrorLog.where(status: "resolved").count

puts JSON.generate(result)
