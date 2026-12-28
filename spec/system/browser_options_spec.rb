# frozen_string_literal: true

require "rails_helper"

# hardening-1-0-rc2/T91, REQ-106. The browser a system spec drives gets the
# options spec/support/capybara.rb registers. From February 2026 it got none:
# `driven_by :cuprite` registered Rails' own Cuprite driver over RED's, so
# Chrome ran on Ferrum's defaults (a 5 s protocol timeout, a 1400x1400
# window, FERRUM_PROCESS_TIMEOUT for its start) and the start limit CI's
# failures named was not the one written here.
RSpec.describe "The browser system specs drive", type: :system do
  it "is RED's registered driver, with RED's options" do
    options = page.driver.browser.options

    expect(Capybara.current_driver).to eq(:red_cuprite)
    expect(options.process_timeout).to eq(15)
    expect(options.window_size).to eq([ 1400, 900 ])
    expect(options.headless).to be_truthy
    expect(options.browser_options).to include("no-sandbox" => nil, "disable-dev-shm-usage" => nil)
  end
end
