# frozen_string_literal: true

require "rails_helper"

# hardening-1-0-rc2/REQ-107. One example's settings must not reach the next,
# whether or not its spec resets them (spec/support/configuration_isolation.rb).
# The first examples each change the configuration a different way and leave it
# changed; the last looks at what's left.
RSpec.describe "The configuration an example leaves behind", order: :defined do
  it "may have a channel turned on" do
    RailsErrorDashboard.configure do |config|
      config.enable_slack_notifications = true
      config.slack_webhook_url = "https://hooks.slack.test/left-behind"
    end

    expect(RailsErrorDashboard.configuration.enable_slack_notifications).to be(true)
  end

  it "may have a list and a hash added to in place" do
    RailsErrorDashboard.configuration.ignored_exceptions << "LeftBehind"
    RailsErrorDashboard.configuration.custom_severity_rules["LeftBehind"] = :low

    expect(RailsErrorDashboard.configuration.ignored_exceptions).to include("LeftBehind")
  end

  it "may have a callback added to a list inside a hash" do
    RailsErrorDashboard.on_error_resolved { |_error| nil }

    expect(RailsErrorDashboard.configuration.notification_callbacks[:error_resolved].size).to eq(1)
  end

  it "is gone by the next example, which has the app's own settings (hardening-1-0-rc2/REQ-107)" do
    expect_the_apps_settings
  end

  it "may be the gem's defaults, not the app's" do
    RailsErrorDashboard.reset_configuration!

    expect(RailsErrorDashboard.configuration.custom_severity_rules).to be_empty
  end

  it "is gone after a reset too (hardening-1-0-rc2/REQ-107)" do
    expect_the_apps_settings
  end

  # As spec/dummy/config/initializers/rails_error_dashboard.rb sets them.
  def expect_the_apps_settings
    config = RailsErrorDashboard.configuration

    expect(config.enable_slack_notifications).to be(false)
    expect(config.slack_webhook_url).to be_nil
    expect(config.ignored_exceptions).to eq([ "ActionController::RoutingError" ])
    expect(config.custom_severity_rules).to eq("CustomPaymentError" => :critical, "CustomValidationError" => :low)
    expect(config.notification_callbacks[:error_resolved]).to be_empty
  end
end
