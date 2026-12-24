# frozen_string_literal: true

require "rails_helper"

# hardening-1-0-rc2/REQ-79: pre-0.12 duplicates can leave a resolved error
# sharing its group identity with an open one. Assigning the resolved one, or
# moving it to "new", would give that identity two open errors, which the
# unique index refuses. The dashboard answered HTTP 500 with the database's
# message; it now changes nothing and points at the open error.
RSpec.describe "Reopening a resolved error whose group an open error holds", type: :request do
  let!(:application) { create(:application) }
  let(:at) { Time.utc(2026, 11, 20, 12) }
  let!(:resolved) do
    create(:error_log, application: application, error_hash: "twin-hash", environment: "production", occurred_at: at,
                       resolved: true, status: "resolved", resolved_at: at + 1.hour)
  end
  let!(:open) do
    create(:error_log, application: application, error_hash: "twin-hash", environment: "production", occurred_at: at,
                       resolved: false, status: "new", error_type: "OpenTwinError")
  end

  before do
    RailsErrorDashboard.configuration.authenticate_with = -> { true }
    # The dashboard runs protect_from_forgery with: :exception; request specs
    # carry no token.
    ActionController::Base.allow_forgery_protection = false
  end

  after do
    RailsErrorDashboard.configuration.authenticate_with = nil
    ActionController::Base.allow_forgery_protection = true
  end

  def open_error_link
    follow_redirect!
    expect(response).to have_http_status(:ok)
    Nokogiri::HTML(response.body).at_css("#red-open-duplicate a")&.[]("href")
  end

  it "answers an assignment with a redirect, a message naming the open error, and a link to it (hardening-1-0-rc2/REQ-79)" do
    post "/error_dashboard/errors/#{resolved.id}/assign", params: { assigned_to: "Ada" }

    expect(response).to redirect_to(%r{/error_dashboard/errors/#{resolved.id}\b})
    expect(flash[:alert]).to include("##{open.id}")
    expect(open_error_link).to match(%r{/error_dashboard/errors/#{open.id}\b})
    expect(resolved.reload).to have_attributes(resolved: true, status: "resolved", assigned_to: nil)
    expect(open.reload.assigned_to).to be_nil
  end

  it "answers a move to new the same way (hardening-1-0-rc2/REQ-79)" do
    post "/error_dashboard/errors/#{resolved.id}/update_status", params: { status: "new" }

    expect(response).to redirect_to(%r{/error_dashboard/errors/#{resolved.id}\b})
    expect(flash[:alert]).to include("##{open.id}")
    expect(open_error_link).to match(%r{/error_dashboard/errors/#{open.id}\b})
    expect(resolved.reload).to have_attributes(resolved: true, status: "resolved")
  end

  it "still refuses, without a link, when the open error is gone by the time it looks (hardening-1-0-rc2/REQ-79)" do
    allow(RailsErrorDashboard::Queries::UnresolvedTwin).to receive(:call).and_return(nil)

    post "/error_dashboard/errors/#{resolved.id}/assign", params: { assigned_to: "Ada" }

    expect(flash[:alert]).to be_present
    expect(flash[:alert]).not_to include("##{open.id}")
    expect(open_error_link).to be_nil
    expect(resolved.reload.resolved).to be(true)
  end

  it "shows no link after an ordinary reopen (hardening-1-0-rc2/REQ-79)" do
    open.update!(resolved: true, status: "resolved", resolved_at: at + 2.hours)

    post "/error_dashboard/errors/#{resolved.id}/update_status", params: { status: "new" }

    expect(flash[:alert]).to be_nil
    expect(open_error_link).to be_nil
    expect(resolved.reload).to have_attributes(resolved: false, status: "new")
  end
end
