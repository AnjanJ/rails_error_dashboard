# frozen_string_literal: true

require "rails_helper"
require "rails_error_dashboard/plugins/audit_log_plugin"
require "rails_error_dashboard/plugins/metrics_plugin"
require "rails_error_dashboard/plugins/jira_integration_plugin"

# hardening-1-0-rc2/REQ-47: the three plugins the gem ships are starting points.
# Their descriptions said they sent metrics and created Jira tickets, which
# they don't: those calls are commented out.
RSpec.describe "The built-in example plugins" do
  [
    RailsErrorDashboard::Plugins::AuditLogPlugin,
    RailsErrorDashboard::Plugins::MetricsPlugin,
    RailsErrorDashboard::Plugins::JiraIntegrationPlugin
  ].each do |plugin|
    it "#{plugin.name.demodulize} describes itself as an example" do
      expect(plugin.new.description).to start_with("Example:")
    end
  end

  it "JiraIntegrationPlugin groups the digits of the occurrence count in the ticket's text (hardening-1-0-rc2/REQ-166)" do
    allow(RailsErrorDashboard::Logger).to receive(:info)
    plugin = RailsErrorDashboard::Plugins::JiraIntegrationPlugin.new(only_critical: false)

    plugin.on_error_logged(create(:error_log, occurrence_count: 1_234))

    expect(RailsErrorDashboard::Logger).to have_received(:info).with(a_string_including("*Occurrences:* 1,234\\n"))
  end

  %w[docs/PLUGIN_SYSTEM.md _features/plugin-system.md].each do |doc|
    it "#{doc} registers no Jira example plugin" do
      text = File.read(File.expand_path("../../../#{doc}", __dir__))

      expect(text).not_to match(/register_plugin\(\s*RailsErrorDashboard::Plugins::JiraIntegrationPlugin/)
    end
  end
end
