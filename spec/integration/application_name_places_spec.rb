# frozen_string_literal: true

require "rails_helper"

# hardening-1-0-rc2/REQ-112 (names). Errors are filed under
# RailsErrorDashboard.resolved_application_name. The storm and burst messages,
# the tracer, the dashboard's layout and its settings page each worked the name
# out in their own way, so they could name an application that has no errors.
RSpec.describe "Every place that names the application", type: :request do
  let(:config) { RailsErrorDashboard.configuration }
  let(:module_name) { Rails.application.class.module_parent_name }

  around do |example|
    saved = ENV["APPLICATION_NAME"]
    example.run
  ensure
    saved.nil? ? ENV.delete("APPLICATION_NAME") : ENV["APPLICATION_NAME"] = saved
  end

  before do
    RailsErrorDashboard.reset_configuration!
    config.authenticate_with = -> { true }
  end

  after { RailsErrorDashboard.reset_configuration! }

  # What each channel was sent, by channel.
  def channel_messages
    urls = { slack: "https://hooks.slack.com/services/T/B/names", discord: "https://discord.com/api/webhooks/1/names",
             telegram: "https://api.telegram.org/bot123:names/sendMessage", webhook: "https://example.com/hooks/names" }
    config.enable_slack_notifications = config.enable_discord_notifications = true
    config.enable_telegram_notifications = config.enable_webhook_notifications = true
    config.slack_webhook_url = urls[:slack]
    config.discord_webhook_url = urls[:discord]
    config.telegram_bot_token = "123:names"
    config.telegram_chat_id = "-100"
    config.webhook_urls = [ urls[:webhook] ]
    sent = {}
    urls.each { |channel, url| stub_request(:post, url).to_return { |request| (sent[channel] = JSON.parse(request.body)) && { status: 200, body: "{}" } } }

    yield

    { slack: sent[:slack]["text"], discord: sent[:discord]["content"], telegram: sent[:telegram]["text"], webhook: sent[:webhook].to_json }
  end

  # The application_name setting, the APPLICATION_NAME variable, and the name
  # they give (nil: the Rails app's module name).
  {
    "a configured name" => [ "Shop", "FromEnv", "Shop" ],
    "an empty name and APPLICATION_NAME" => [ "", "FromEnv", "FromEnv" ],
    "no name and APPLICATION_NAME" => [ nil, "FromEnv", "FromEnv" ],
    "an empty name alone" => [ "", nil, nil ],
    "nothing set" => [ nil, nil, nil ]
  }.each do |given, (setting, variable, expected)|
    context "with #{given}" do
      let(:name) { expected || module_name }

      before do
        variable ? ENV["APPLICATION_NAME"] = variable : ENV.delete("APPLICATION_NAME")
        config.application_name = setting
      end

      {
        "storm" => -> { RailsErrorDashboard::StormNotificationJob.perform_now(started_at: Time.current.iso8601) },
        "burst" => -> { RailsErrorDashboard::NotificationBurstSummaryJob.perform_now(limit: 3, window_seconds: 60) }
      }.each do |message, deliver|
        it "the #{message} message says it on every channel (hardening-1-0-rc2/REQ-112)" do
          expect(channel_messages(&deliver).values).to all(include(name))
        end
      end

      it "the tracer's spans carry it (hardening-1-0-rc2/REQ-112)" do
        expect(RailsErrorDashboard::Integrations::Tracer.send(:base_attributes))
          .to include("rails_error_dashboard.service_name" => name)
      end

      it "the dashboard's title and sidebar show it (hardening-1-0-rc2/REQ-112)" do
        get "/error_dashboard/errors"

        page = Nokogiri::HTML(response.body)
        logo = page.at_css("a.red-sidebar-logo")
        expect(page.at_css("title").text).to end_with("#{name} - RED")
        expect(logo["title"]).to eq("Back to #{name}")
        expect(logo.text).to match(/#{name}\s+·\s+test/)
      end

      it "the settings page shows it, and whether it was set (hardening-1-0-rc2/REQ-112)" do
        get "/error_dashboard/settings"

        code = Nokogiri::HTML(response.body).css("code").find { |node| node.text == name }
        expect(code).to be_present
        expect(code.parent.at_css("small").text.strip).to eq(setting.present? ? "(Configured)" : "Auto-detected")
      end
    end
  end

  it "the sidebar still shows the application the page is filtered by" do
    config.application_name = "Shop"
    create(:application, name: "Shop")
    other = create(:application, name: "Warehouse")

    get "/error_dashboard/errors", params: { application_id: other.id }

    expect(Nokogiri::HTML(response.body).at_css("a.red-sidebar-logo").text).to match(/Warehouse\s+·\s+test/)
  end
end
