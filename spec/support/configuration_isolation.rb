# frozen_string_literal: true

# Runs each example on its own copy of RED's configuration, and puts the one it
# found back afterwards (hardening-1-0-rc2/REQ-107).
#
# The configuration is one object per process, so whatever an example sets on it
# reaches every later one until something resets it. Many specs reset it in an
# after hook, but nothing covered the ones that don't, and the leak shows up as
# another file's failure under some seeds: job_enqueue_upgrade_note_spec left
# Slack on, and webhook_contract_spec's baseline alert posted to it (seed 41161
# on main, 2026-12-31). reset_configuration! in a shared hook wouldn't do: it
# gives the gem's defaults, where a spec run on its own gets the dummy app's.
#
# Lists and hashes are copied too, all the way down, for an example that adds to
# one in place: notification_callbacks is a hash of lists.
module ConfigurationIsolation
  def self.around
    found = RailsErrorDashboard.configuration
    RailsErrorDashboard.configuration = copy(found)
    yield
  ensure
    RailsErrorDashboard.configuration = found
  end

  def self.copy(configuration)
    configuration.dup.tap do |copy|
      copy.instance_variables.each { |name| copy.instance_variable_set(name, copy_value(copy.instance_variable_get(name))) }
    end
  end

  # Not deep_dup: that would also copy a callback, a logger or a class.
  def self.copy_value(value)
    case value
    when Hash then value.dup.transform_values! { |inner| copy_value(inner) }
    when Array then value.map { |inner| copy_value(inner) }
    when Set, String then value.dup
    else value
    end
  end
end

RSpec.configure do |config|
  config.around { |example| ConfigurationIsolation.around { example.run } }
end
