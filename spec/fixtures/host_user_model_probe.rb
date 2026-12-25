# frozen_string_literal: true

# Run by spec/integration/host_user_model_spec.rb, in a process of its own:
#
#   ruby spec/fixtures/host_user_model_probe.rb named|user|missing
#
# Boots the dummy app as a host whose user model is
#   named    called HostAccount, and named in config.user_model;
#   user     called User, with config.user_model left unset;
#   missing  not there: config.user_model names a class the host doesn't have,
# and prints, as one line of JSON, what an error's `user` is in that host.
#
# A process of its own because the association is defined when RED's models
# load, from what the host has set by then. The host's model is defined
# before the app initializes, as a host's own class is there before RED's
# models are. It reads RED's applications table, which stands in for a users
# table the dummy app doesn't have; its e-mail is made from the row's name.
mode = ARGV.fetch(0)
root = File.expand_path("../..", __dir__)
ENV["RAILS_ENV"] = "test"
ENV["DATABASE_URL"] = "sqlite3::memory:"

require File.join(root, "spec/dummy/config/application.rb")
require "json"

host_model = lambda do |name|
  Object.const_set(name, Class.new(ActiveRecord::Base) do
    self.table_name = "rails_error_dashboard_applications"

    def email
      "#{name}@example.com"
    end
  end)
end

case mode
when "named"
  host_model.call("HostAccount")
  RailsErrorDashboard.configure { |config| config.user_model = "HostAccount" }
when "user"
  host_model.call("User")
when "missing"
  RailsErrorDashboard.configure { |config| config.user_model = "GhostUser" }
else
  abort "unknown mode #{mode.inspect}"
end

require File.join(root, "spec/dummy/config/environment.rb")

ActiveRecord::Schema.verbose = false
ActiveRecord::Migration.verbose = false
load File.join(root, "spec/dummy/db/schema.rb")

red = RailsErrorDashboard
application = red::Application.create!(name: "ada")
error = red::ErrorLog.create!(application: application, user_id: application.id, error_type: "ProbeError",
                              message: "probe", occurred_at: Time.current, error_hash: "host-user-probe")
occurrence = red::ErrorOccurrence.create!(error_log: error, occurred_at: Time.current, user_id: application.id)
error = red::ErrorLog.find(error.id)
occurrence = red::ErrorOccurrence.find(occurrence.id)

slack = begin
  red::Services::SlackPayloadBuilder.user_block(error, red::I18nStore::DEFAULT_LOCALE)[:fields].first[:text]
rescue StandardError => e
  "#{e.class}: #{e.message}"
end

puts JSON.generate(
  "mode" => mode,
  "user_model" => red.configuration.user_model,
  "association" => red::ErrorLog.reflect_on_association(:user)&.class_name,
  "occurrence_association" => red::ErrorOccurrence.reflect_on_association(:user)&.class_name,
  "user" => error.user&.class&.name,
  "user_is_the_row" => error.user&.id == application.id,
  "user_email" => error.user_email,
  "occurrence_user" => occurrence.user&.class&.name,
  "slack_user_field" => slack
)
