# frozen_string_literal: true

require "rails_helper"

# Every flash message the dashboard sets is shown (hardening-1-0-rc2/REQ-180).
#
# The flash script at the end of <body> runs while the page parses. showToast
# used to be defined inside a DOMContentLoaded handler, which runs later, so
# every flash raised a ReferenceError and none was ever seen. Cuprite doesn't
# fail an example on a page's JavaScript error, so these look for the toast.
RSpec.describe "Flash messages", type: :system do
  let!(:application) { create(:application) }

  def toast
    find(".toast-container .toast.show", wait: 5)
  end

  it "shows the notice after Send Test Error (hardening-1-0-rc2/REQ-180)" do
    visit_dashboard("/settings")
    wait_for_page_load

    accept_confirm { click_button I18n.t("red.settings.test_error.submit") }
    wait_for_page_load

    expect(toast).to have_text(I18n.t("red.flash.test_error.logged"))
  end

  it "shows the alert when a page's feature is off (hardening-1-0-rc2/REQ-180)" do
    RailsErrorDashboard.configuration.enable_system_health = false

    visit_dashboard("/errors/job_health_summary")
    wait_for_page_load

    # An alert is the danger toast.
    feature = I18n.t("red.flash.features.system_health")
    expect(page).to have_css(".toast-container .toast.show.bg-danger", text: feature, wait: 5)
  end

  it "shows a message's markup as text, never as elements (hardening-1-0-rc2/REQ-180)" do
    visit_dashboard("/errors")
    wait_for_page_load

    # A flash can carry an exception's message (Send Test Error's and the
    # diagnostic dump's failures), which is not the dashboard's markup.
    markup = %(<img id="red-flash-injected" src="x"> <b>bold</b>)
    page.execute_script("window.showToast(arguments[0], 'danger')", markup)

    expect(toast).to have_text(markup)
    expect(page).to have_no_css("#red-flash-injected")
    expect(page).to have_no_css(".toast-container b")
  end

  it "shows the message when Bootstrap's script didn't load (hardening-1-0-rc2/REQ-180)" do
    visit_dashboard("/errors")
    wait_for_page_load

    # The layout must work with its CDNs unavailable (CLAUDE.md, rule 6).
    page.execute_script(<<~JS)
      var saved = window.bootstrap;
      window.bootstrap = undefined;
      try { window.showToast('Shown without Bootstrap', 'success'); } finally { window.bootstrap = saved; }
    JS

    expect(toast).to have_text("Shown without Bootstrap")
  end
end
