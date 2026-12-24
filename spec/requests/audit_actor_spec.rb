# frozen_string_literal: true

require "rails_helper"

# config.dashboard_actor names who resolved or muted an error from the host's
# login, so the audit trail doesn't rest on a text box. Without it, or when it
# gives nothing or raises, the typed name is kept and marked unverified.
RSpec.describe "Audit actor", type: :request do
  let!(:application) { create(:application) }
  let(:config) { RailsErrorDashboard.configuration }

  before do
    config.authenticate_with = -> { true }
    ActionController::Base.allow_forgery_protection = false
  end

  after do
    RailsErrorDashboard.reset_configuration!
    ActionController::Base.allow_forgery_protection = true
  end

  # Each action, the column its name goes to and its verified mark.
  def self.actions
    {
      "resolve" => %w[resolved_by_name resolved_by_verified],
      "mute" => %w[muted_by muted_by_verified],
      "batch resolve" => %w[resolved_by_name resolved_by_verified],
      "batch mute" => %w[muted_by muted_by_verified]
    }
  end

  def columns_for(action) = self.class.actions.fetch(action)

  def errors_for(action)
    Array.new(action.start_with?("batch") ? 2 : 1) { create(:error_log, application: application) }
  end

  def perform(action, errors, typed, headers: {})
    ids = errors.map(&:id)
    case action
    when "resolve" then post "/error_dashboard/errors/#{ids.first}/resolve", params: { resolved_by_name: typed }, headers: headers
    when "mute" then post "/error_dashboard/errors/#{ids.first}/mute", params: { muted_by: typed, reason: "noisy" }, headers: headers
    when "batch resolve"
      post "/error_dashboard/errors/batch_action", params: { action_type: "resolve", error_ids: ids, resolved_by_name: typed }, headers: headers
    when "batch mute"
      post "/error_dashboard/errors/batch_action", params: { action_type: "mute", error_ids: ids, muted_by: typed, reason: "noisy" }, headers: headers
    end
  end

  # [name, verified] on every error the action touched.
  def recorded(action, typed, headers: {})
    errors = errors_for(action)
    perform(action, errors, typed, headers: headers)
    expect(response).to have_http_status(:redirect)
    errors.map { |error| error.reload.attributes.values_at(*columns_for(action)) }
  end

  actions.each_key do |action|
    describe action do
      it "records the name the setting returns, verified, and ignores the typed one (hardening-1-0-rc2/REQ-36)" do
        config.dashboard_actor = -> { "a@x" }

        expect(recorded(action, "Typed Name")).to all(eq([ "a@x", true ]))
      end

      it "runs the setting in the controller, as authenticate_with runs (hardening-1-0-rc2/REQ-36)" do
        config.dashboard_actor = -> { request.headers["X-Signed-In"] }

        expect(recorded(action, "Typed Name", headers: { "X-Signed-In" => "b@y" })).to all(eq([ "b@y", true ]))
      end

      it "records the typed name, unverified, while the setting is unset (hardening-1-0-rc2/REQ-37)" do
        expect(config.dashboard_actor).to be_nil

        expect(recorded(action, "Typed Name")).to all(eq([ "Typed Name", false ]))
      end

      it "records the typed name, unverified, when the setting returns nil or blank (hardening-1-0-rc2/REQ-37)" do
        [ nil, "  " ].each do |answer|
          config.dashboard_actor = -> { answer }

          expect(recorded(action, "Typed Name")).to all(eq([ "Typed Name", false ]))
        end
      end

      it "completes with the typed name, unverified, when the setting raises (hardening-1-0-rc2/REQ-38)" do
        config.dashboard_actor = -> { raise "no session" }
        allow(Rails.logger).to receive(:error).and_call_original

        expect(recorded(action, "Typed Name")).to all(eq([ "Typed Name", false ]))
        expect(Rails.logger).to have_received(:error).with(/dashboard_actor raised RuntimeError/).once
      end
    end
  end

  it "cuts a long name to 255 characters, the column's limit on MySQL (hardening-1-0-rc2/REQ-36)" do
    config.dashboard_actor = -> { "a" * 300 }

    expect(recorded("resolve", "Typed Name")).to eq([ [ "a" * 255, true ] ])
  end

  it "keeps the typed assignee whatever the setting returns (hardening-1-0-rc2/REQ-36)" do
    config.dashboard_actor = -> { "a@x" }
    error = create(:error_log, application: application)

    post "/error_dashboard/errors/#{error.id}/assign", params: { assigned_to: "Bob" }

    expect(error.reload.assigned_to).to eq("Bob")
  end

  it "marks the issue webhook's \"Webhook\" as verified (hardening-1-0-rc2/REQ-36)" do
    secret = "audit-actor-webhook-secret"
    config.enable_issue_tracking = true
    config.issue_webhook_secret = secret
    config.issue_tracker_token = nil
    error = create(:error_log, application: application, external_issue_provider: "github", external_issue_number: 42,
                               external_issue_repo: "acme/api", external_issue_url: "https://github.com/acme/api/issues/42")
    body = { action: "closed", issue: { number: 42, html_url: "https://github.com/acme/api/issues/42" },
             repository: { full_name: "acme/api" }, sender: { login: "someone" } }.to_json

    post "/error_dashboard/webhooks/github", params: body,
      headers: { "Content-Type" => "application/json", "X-Hub-Signature-256" => "sha256=" + OpenSSL::HMAC.hexdigest("SHA256", secret, body) }

    expect(error.reload.attributes.values_at("resolved", "resolved_by_name", "resolved_by_verified")).to eq([ true, "Webhook", true ])
  end

  describe "where the name goes next" do
    before { config.dashboard_actor = -> { "a@x" } }

    it "writes the mute comment in the recorded name (hardening-1-0-rc2/REQ-68)" do
      [ "mute", "batch mute" ].each do |action|
        errors = errors_for(action)

        perform(action, errors, "Typed Name")

        errors.each { |error| expect(error.reload.comments.pluck(:author_name)).to eq([ "a@x" ]) }
      end
    end

    it "gives the resolution callbacks the recorded name (hardening-1-0-rc2/REQ-68)" do
      allow(RailsErrorDashboard::Services::ResolutionCallbacks).to receive(:call).and_call_original

      [ "resolve", "batch resolve" ].each do |action|
        errors = errors_for(action)

        perform(action, errors, "Typed Name")

        errors.each do |error|
          expect(RailsErrorDashboard::Services::ResolutionCallbacks).to have_received(:call).with(error, resolved_by: "a@x")
        end
      end
    end
  end

  # hardening-1-0-rc2/REQ-72: a status change to resolved records the resolver
  # as resolving does, and the status and snooze comments name who acted. The
  # error is assigned to someone else and carries an earlier resolver's name.
  describe "a status change and a snooze" do
    let(:error) do
      create(:error_log, application: application, status: "investigating", assigned_to: "dana",
                         resolved_by_name: "Earlier Resolver")
    end

    before { allow(RailsErrorDashboard::Services::ResolutionCallbacks).to receive(:call).and_call_original }

    def resolve_by_status
      post "/error_dashboard/errors/#{error.id}/update_status", params: { status: "resolved", comment: "fixed" }
      expect(response).to have_http_status(:redirect)
      error.reload
    end

    def snooze(target)
      post "/error_dashboard/errors/#{target.id}/snooze", params: { hours: 1, reason: "deploy" }
      expect(response).to have_http_status(:redirect)
      target.reload.comments.last.author_name
    end

    it "records the setting's name, verified, in the comment and for the callbacks" do
      config.dashboard_actor = -> { "a@x" }

      resolve_by_status

      expect(error.attributes.values_at("status", "resolved_by_name", "resolved_by_verified")).to eq([ "resolved", "a@x", true ])
      expect(error.comments.last.author_name).to eq("a@x")
      expect(RailsErrorDashboard::Services::ResolutionCallbacks).to have_received(:call).with(error, resolved_by: "a@x")
    end

    it "records no name without the setting, neither the assignee's nor the earlier one" do
      resolve_by_status

      expect(error.attributes.values_at("status", "resolved_by_name", "resolved_by_verified")).to eq([ "resolved", nil, false ])
      expect(error.comments.last.author_name).to eq("System")
      expect(RailsErrorDashboard::Services::ResolutionCallbacks).to have_received(:call).with(error, resolved_by: nil)
    end

    it "writes the snooze comment in the setting's name, else as System, never the assignee's" do
      config.dashboard_actor = -> { "a@x" }
      expect(snooze(error)).to eq("a@x")

      config.dashboard_actor = nil
      expect(snooze(create(:error_log, application: application, assigned_to: "dana"))).to eq("System")
    end
  end

  it "clears the verified mark with the name on unmute, one or in a batch (hardening-1-0-rc2/REQ-69)" do
    config.dashboard_actor = -> { "a@x" }
    single, first, second = Array.new(3) { create(:error_log, application: application) }
    perform("batch mute", [ single, first, second ], "Typed Name")
    expect([ single, first, second ].map { |error| error.reload.muted_by_verified }).to all(be(true))

    post "/error_dashboard/errors/#{single.id}/unmute"
    post "/error_dashboard/errors/batch_action", params: { action_type: "unmute", error_ids: [ first.id, second.id ] }

    [ single, first, second ].each do |error|
      expect(error.reload.attributes.values_at("muted", "muted_by", "muted_by_verified")).to eq([ false, nil, nil ])
    end
  end

  # On a database without the two columns, writing one raises
  # ActiveModel::UnknownAttributeError. A stubbed column_names can't show that:
  # Rails drops a column column_names doesn't list from the UPDATE without a
  # word, so this checks what the commands hand to update!.
  it "still resolves and mutes before the migration that adds the marks has run (hardening-1-0-rc2/REQ-37)" do
    config.dashboard_actor = -> { "a@x" }
    marks = %w[resolved_by_verified muted_by_verified]
    allow(RailsErrorDashboard::ErrorLog).to receive(:column_names).and_wrap_original { |original| original.call - marks }
    written = []
    allow_any_instance_of(RailsErrorDashboard::ErrorLog).to receive(:update!).and_wrap_original do |original, attributes|
      written << attributes.keys.map(&:to_s)
      original.call(attributes)
    end

    self.class.actions.each_key do |action|
      name_column, _mark = columns_for(action)

      expect(recorded(action, "Typed Name")).to all(eq([ "a@x", nil ])), action
      expect(RailsErrorDashboard::ErrorLog.last.public_send(name_column)).to eq("a@x")
    end
    single, *batch = RailsErrorDashboard::ErrorLog.where(muted: true).order(:id).ids
    post "/error_dashboard/errors/#{single}/unmute"
    post "/error_dashboard/errors/batch_action", params: { action_type: "unmute", error_ids: batch }

    expect(RailsErrorDashboard::ErrorLog.where(muted: true)).to be_empty
    expect(written.size).to eq(9)
    expect(written.flatten & marks).to be_empty
  end
end
