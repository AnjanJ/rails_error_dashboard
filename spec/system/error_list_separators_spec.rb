# frozen_string_literal: true

require "rails_helper"

# hardening-1-0-rc2/REQ-117. The browser builds the tab's title from the count
# the page gives it, so it is read there.
RSpec.describe "Thousands separators on the error list", :search_matches, type: :system do
  let!(:application) { create(:application) }

  it "shows them in the pager, the unresolved counts and the tab's title (hardening-1-0-rc2/REQ-117)" do
    create_search_matches(1_234, application: application)

    visit_dashboard("/errors?page=49")
    wait_for_page_load

    expect(page).to have_content("Showing 1,201–1,225 of 1,234 errors")
    expect(page).to have_content("row-1201.")
    expect(page).to have_css("main strong", text: /\A1,234\z/, count: 2)
    expect(page).to have_css("a.filter-pill", text: "1,234")
    expect(page).to have_title(/\A\(1,234\) /)
  end

  it "leaves the title alone when nothing is unresolved (hardening-1-0-rc2/REQ-117)" do
    visit_dashboard("/errors")
    wait_for_page_load

    expect(page).not_to have_title(/\A\(/)
  end

  it "shows them in the dashboard's language (hardening-1-0-rc2/REQ-142)" do
    create_search_matches(1_234, application: application)
    RailsErrorDashboard.configuration.dashboard_locale = "de"

    visit_dashboard("/errors?page=49")
    wait_for_page_load

    expect(page).to have_css("main strong", text: /\A1\.234\z/, count: 2)
    expect(page).to have_title(/\A\(1\.234\) /)
  ensure
    RailsErrorDashboard.configuration.dashboard_locale = "en"
  end
end
