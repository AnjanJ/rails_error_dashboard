# frozen_string_literal: true

require "rails_helper"

# hardening-1-0-rc2/REQ-117. The cap is lowered so the browser needs 60 rows,
# not a thousand; the request spec uses the real one.
RSpec.describe "Searching past the count cap", :search_matches, type: :system do
  let!(:application) { create(:application) }

  it "shows the capped total and pages to the last match with next (hardening-1-0-rc2/REQ-117)" do
    stub_const("RailsErrorDashboard::Queries::ErrorsList::SEARCH_COUNT_CAP", 30)
    create_search_matches(60, application: application)

    visit_dashboard("/errors")
    wait_for_page_load
    find("#globalSearch").send_keys("needle", :enter)

    expect(page).to have_content("Showing 1–25 of 30+ errors")
    find("nav.pagy-bootstrap li.next a").click
    expect(page).to have_content("Showing 26–50 of 30+ errors")
    find("nav.pagy-bootstrap li.next a").click
    expect(page).to have_content("Showing 51–60 of 30+ errors")
    expect(page).to have_content("row-60.")
    expect(page).to have_css("nav.pagy-bootstrap li.next.disabled")
  end
end
