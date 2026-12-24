# frozen_string_literal: true

require "rails_helper"

# The error page marks a resolver's or a muter's name that wasn't verified by
# config.dashboard_actor, and with the setting on, the resolve and mute forms
# don't ask for a name they would ignore.
RSpec.describe "Audit actor on the error page", type: :request do
  let!(:application) { create(:application) }
  let(:config) { RailsErrorDashboard.configuration }

  before { config.authenticate_with = -> { true } }
  after { RailsErrorDashboard.reset_configuration! }

  def page_for(error)
    get "/error_dashboard/errors/#{error.id}"
    expect(response).to have_http_status(:ok)
    Nokogiri::HTML(response.body)
  end

  # The names on the page that carry the unverified mark.
  def marked_names(doc)
    doc.css(".red-actor-unverified").map { |mark| mark.parent.text.squish }
  end

  def resolved(verified)
    create(:error_log, application: application, resolved: true, resolved_at: 1.hour.ago, status: "resolved",
                       resolved_by_name: "Typed Resolver", resolved_by_verified: verified)
  end

  def muted(verified)
    create(:error_log, application: application, muted: true, muted_at: 1.hour.ago, muted_by: "Typed Muter",
                       muted_by_verified: verified)
  end

  it "marks a resolver typed in the form, and one recorded before the upgrade (hardening-1-0-rc2/REQ-39)" do
    [ false, nil ].each do |verified|
      marks = marked_names(page_for(resolved(verified)))

      expect(marks.size).to eq(1), "resolved_by_verified #{verified.inspect}"
      expect(marks.first).to include("Typed Resolver", "unverified")
    end
  end

  it "doesn't mark a resolver the setting gave (hardening-1-0-rc2/REQ-39)" do
    doc = page_for(resolved(true))

    expect(doc.text).to include("Typed Resolver")
    expect(marked_names(doc)).to be_empty
  end

  it "marks a muter typed in the form, and not one the setting gave (hardening-1-0-rc2/REQ-39)" do
    [ false, nil ].each do |verified|
      marks = marked_names(page_for(muted(verified)))

      expect(marks.size).to eq(1), "muted_by_verified #{verified.inspect}"
      expect(marks.first).to include("Typed Muter")
    end
    expect(marked_names(page_for(muted(true)))).to be_empty
  end

  it "never marks the assignee (hardening-1-0-rc2/REQ-39)" do
    error = create(:error_log, application: application, assigned_to: "Bob", assigned_at: 1.hour.ago, status: "in_progress")

    doc = page_for(error)

    expect(doc.text).to include("Bob")
    expect(marked_names(doc)).to be_empty
  end

  describe "the resolve and mute forms" do
    let(:error) { create(:error_log, application: application) }

    it "say the signed-in user is recorded, and ask for no name, with the setting on (hardening-1-0-rc2/REQ-67)" do
      config.dashboard_actor = -> { "a@x" }

      doc = page_for(error)

      %w[resolveModal muteModal].each do |modal|
        form = doc.at_css("##{modal} form")
        expect(form.css("input[name='resolved_by_name'], input[name='muted_by']")).to be_empty, modal
        expect(form.text).to include("Recorded as the signed-in user"), modal
      end
    end

    it "ask for the name with the setting off (hardening-1-0-rc2/REQ-67)" do
      doc = page_for(error)

      expect(doc.at_css("#resolveModal input[name='resolved_by_name'][required]")).to be_present
      expect(doc.at_css("#muteModal input[name='muted_by']")).to be_present
      expect(doc.text).not_to include("Recorded as the signed-in user")
    end

    it "never run the setting while rendering (hardening-1-0-rc2/REQ-67)" do
      ran = false
      config.dashboard_actor = -> { ran = true }

      page_for(error)

      expect(ran).to be false
    end
  end
end
