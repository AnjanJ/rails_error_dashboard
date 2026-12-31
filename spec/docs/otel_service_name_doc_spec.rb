# frozen_string_literal: true

require "rails_helper"

# hardening-1-0-rc2/REQ-112 (names). These pages say what the tracer's service
# name falls back to. They said application_name alone, which leaves out what
# an app that never set one gets. The order is read from the tracer itself.
RSpec.describe "What the docs say otel_service_name falls back to" do
  root = RailsErrorDashboard::Engine.root
  pages = %w[
    README.md
    docs/guides/CONFIGURATION.md
    _guides/configuration.md
    lib/generators/rails_error_dashboard/install/templates/initializer.rb
    lib/rails_error_dashboard/configuration.rb
  ]
  words = /\bapplication_name\b|\bAPPLICATION_NAME\b|\bmodule name\b|"Rails Application"/

  around do |example|
    saved = ENV["APPLICATION_NAME"]
    example.run
  ensure
    saved.nil? ? ENV.delete("APPLICATION_NAME") : ENV["APPLICATION_NAME"] = saved
  end

  after { RailsErrorDashboard.reset_configuration! }

  # Gives every source a name of its own, then takes away the one in use, until
  # only the fixed name is left.
  def order_in_code
    config = RailsErrorDashboard.configuration
    config.otel_service_name = nil
    config.application_name = "from the setting"
    ENV["APPLICATION_NAME"] = "from the variable"
    sources = {
      "from the setting" => [ "application_name", -> { config.application_name = nil } ],
      "from the variable" => [ "APPLICATION_NAME", -> { ENV.delete("APPLICATION_NAME") } ],
      Rails.application.class.module_parent_name => [ "module name", -> { allow(Rails.application.class).to receive(:module_parent_name).and_return(nil) } ],
      "Rails Application" => [ '"Rails Application"', nil ]
    }

    order = []
    loop do
      name = RailsErrorDashboard::Integrations::Tracer.send(:base_attributes).fetch("rails_error_dashboard.service_name")
      word, take_away = sources.fetch(name)
      order << word
      break order unless take_away

      take_away.call
    end
  end

  pages.each do |page|
    it "#{page} gives the whole chain, in the code's order (hardening-1-0-rc2/REQ-112)" do
      line = root.join(page).readlines.grep(/otel_service_name.*falls back to/i).sole

      expect(line[/falls back to.*/i].scan(words)).to eq(order_in_code)
    end
  end

  it "the initializer says what application_name is when it isn't set (hardening-1-0-rc2/REQ-112)" do
    line = root.join("lib/generators/rails_error_dashboard/install/templates/initializer.rb").readlines.grep(/# If not set:/).sole

    expect(line.scan(words)).to eq(order_in_code.drop(1))
  end
end
