# frozen_string_literal: true

require "rails_helper"

# hardening-1-0-rc2/REQ-141: text longer than its column or its comment holds.
# It answered 500 on every database (a comment over 10,000 characters, a muting
# name over 255) and on MySQL for a reference, a name and long resolution notes.
RSpec.describe "Text over its limit in a dashboard form (hardening-1-0-rc2/REQ-141)", type: :request do
  let!(:application) { create(:application) }
  let(:error) { create(:error_log, application: application) }
  let(:config) { RailsErrorDashboard.configuration }

  around do |example|
    auth = config.authenticate_with
    tracking = config.enable_issue_tracking
    forgery = ActionController::Base.allow_forgery_protection
    config.authenticate_with = -> { true }
    config.enable_issue_tracking = true
    ActionController::Base.allow_forgery_protection = false
    example.run
  ensure
    config.authenticate_with = auth
    config.enable_issue_tracking = tracking
    ActionController::Base.allow_forgery_protection = forgery
  end

  def error_path(id = error.id)
    "/error_dashboard/errors/#{id}"
  end

  def send_form(action, params)
    params = params.merge(error_ids: [ error.id ]) if action == "batch_action"
    post (action == "batch_action" ? "/error_dashboard/errors/batch_action" : "#{error_path}/#{action}"), params: params
  end

  # Fresh from the database, every column of the error and each comment's text.
  def stored
    [ RailsErrorDashboard::ErrorLog.find(error.id).attributes, comments ]
  end

  def comments
    RailsErrorDashboard::ErrorComment.where(error_log_id: error.id).order(:id).pluck(:body)
  end

  url = ->(length) { "https://github.com/acme/api/issues/7?".ljust(length, "a") }
  text = ->(length) { "a" * length }

  # action, other params, field, its limit, its name, its text, where it is stored
  refused = [
    [ "mute", {}, :reason, 9_979, "Reason", text, :comment ],
    [ "snooze", { hours: "4" }, :reason, 9_977, "Reason", text, :comment ],
    [ "update_status", { status: "in_progress" }, :comment, 9_969, "Comment", text, :comment ],
    [ "resolve", { resolved_by_name: "Ada" }, :resolution_reference, 255, "Reference", text, :resolution_reference ],
    [ "resolve", { resolved_by_name: "Ada" }, :resolution_comment, 16_000, "Resolution notes", text, :resolution_comment ],
    [ "link_issue", {}, :issue_url, 255, "Issue URL", url, :external_issue_url ],
    [ "batch_action", { action_type: "mute" }, :reason, 9_979, "Reason", text, :comment ],
    [ "batch_action", { action_type: "resolve" }, :resolution_comment, 16_000, "Resolution notes", text, :resolution_comment ]
  ]

  refused.each do |action, others, field, limit, name, value, column|
    form = [ action, others[:action_type] ].compact.join(" ")

    it "refuses #{form}'s #{field} at #{limit + 1} characters, naming the field and its limit" do
      before = stored

      send_form(action, others.merge(field => value.call(limit + 1)))

      expect(response).to have_http_status(:found)
      expect(flash[:alert]).to start_with("#{name}: the text is too long. The limit is #{limit.to_fs(:delimited)} characters")
      expect(flash[:alert]).to end_with("Nothing was saved.")
      expect(flash[:notice]).to be_nil
      expect(stored).to eq(before)
      back = action == "batch_action" ? "/error_dashboard/errors" : error_path
      expect(URI(response.location).path).to eq(back)
    end

    it "refuses #{form}'s #{field} at 70,000 characters" do
      before = stored

      send_form(action, others.merge(field => value.call(70_000)))

      expect(response).to have_http_status(:found)
      expect(flash[:alert]).to start_with("#{name}: the text is too long.")
      expect(stored).to eq(before)
    end

    it "stores #{form}'s #{field} at #{limit} characters whole" do
      send_form(action, others.merge(field => value.call(limit)))

      expect(response).to have_http_status(:found)
      expect(flash[:alert]).to be_nil
      kept = column == :comment ? comments.sole : error.reload.public_send(column)
      expect(kept).to end_with(value.call(limit))
    end
  end

  it "stores 16,000 four-byte characters of resolution notes, which is MySQL's column nearly full" do
    send_form("resolve", { resolved_by_name: "Ada", resolution_comment: "\u{1F41B}" * 16_000 })

    expect(flash[:alert]).to be_nil
    expect(error.reload.resolution_comment).to eq("\u{1F41B}" * 16_000)
  end

  # What the form's own limit lets through: a browser counts a line break as
  # one character and sends two.
  describe "line breaks" do
    it "stores resolution notes the form let through" do
      notes = "a" * 15_000 + "\r\n" * 1_000

      send_form("resolve", { resolved_by_name: "Ada", resolution_comment: notes })

      expect(flash[:alert]).to be_nil
      expect(error.reload.resolution_comment).to eq(notes)
    end

    {
      "mute" => [ {}, :reason, "Reason", "9,979" ],
      "snooze" => [ { hours: "4" }, :reason, "Reason", "9,977" ],
      "update_status" => [ { status: "in_progress" }, :comment, "Comment", "9,969" ],
      "batch_action" => [ { action_type: "mute" }, :reason, "Reason", "9,979" ]
    }.each do |action, (others, field, name, limit)|
      it "answers #{action} with the message when they take the comment over its limit" do
        before = stored

        send_form(action, others.merge(field => "a" * 9_900 + "\r\n" * 60))

        expect(response).to have_http_status(:found)
        expect(flash[:alert]).to eq(
          "#{name}: the text is too long. The limit is #{limit} characters, and a line break can count as two. Nothing was saved."
        )
        expect(stored).to eq(before)
      end
    end
  end

  describe "names, cut at 255 as an assignee's is" do
    let(:long) { "n" * 300 }
    let(:cut) { "n" * 255 }

    it "mutes, and the comment carries the same name" do
      send_form("mute", { muted_by: long, reason: "noisy" })

      expect(response).to have_http_status(:found)
      expect(error.reload).to have_attributes(muted: true, muted_by: cut)
      expect(error.comments.pluck(:author_name)).to eq([ cut ])
    end

    it "mutes in a batch" do
      send_form("batch_action", { action_type: "mute", muted_by: long, reason: "noisy" })

      expect(flash[:alert]).to be_nil
      expect(error.reload).to have_attributes(muted: true, muted_by: cut)
      expect(error.comments.pluck(:author_name)).to eq([ cut ])
    end

    it "resolves" do
      send_form("resolve", { resolved_by_name: long })

      expect(response).to have_http_status(:found)
      expect(error.reload).to have_attributes(resolved: true, resolved_by_name: cut)
    end

    it "resolves in a batch" do
      send_form("batch_action", { action_type: "resolve", resolved_by_name: long })

      expect(flash[:alert]).to be_nil
      expect(error.reload).to have_attributes(resolved: true, resolved_by_name: cut)
    end

    it "assigns" do
      send_form("assign", { assigned_to: long })

      expect(response).to have_http_status(:found)
      expect(error.reload.assigned_to).to eq(cut)
    end

    # Cut before it was stripped, this would be 255 spaces: a name the error
    # takes and its comment refuses.
    it "cuts a name after its leading spaces go" do
      send_form("mute", { muted_by: " " * 300 + "Ada", reason: "noisy" })

      expect(response).to have_http_status(:found)
      expect(error.reload.muted_by).to eq("Ada")
    end
  end

  %w[mute batch_action].each do |action|
    it "#{action} stores a reason of 300 characters whole in the comment, and what the column holds in muted_reason" do
      reason = "r" * 299 + "!"
      send_form(action, { action_type: "mute", reason: reason })

      expect(flash[:alert]).to be_nil
      expect(comments).to eq([ "Muted notifications: #{reason}" ])
      held = RailsErrorDashboard::ErrorLog.connection.adapter_name.match?(/mysql|trilogy/i) ? "r" * 255 : reason
      expect(error.reload).to have_attributes(muted: true, muted_reason: held)
    end
  end

  # Text is one cause of a refused write. Another keeps the page it had.
  it "doesn't blame the text for a write refused for another reason" do
    error.update_columns(error_type: "")

    send_form("mute", { reason: "noisy" })

    expect(response).to have_http_status(:internal_server_error)
    expect(flash[:alert]).to be_nil
    expect(error.reload.muted).to be(false)
  end

  # Within their limit as the form counts them, and over it as they were sent.
  it "doesn't blame resolution notes for one either" do
    error.update_columns(error_type: "")
    notes = "a" * 15_000 + "\r\n" * 1_000

    send_form("resolve", { resolved_by_name: "Ada", resolution_comment: notes })
    expect(response).to have_http_status(:internal_server_error)

    send_form("batch_action", { action_type: "resolve", resolution_comment: notes })
    expect(flash[:alert]).to start_with("Batch operation failed")
  end

  it "goes back to the application the page was showing" do
    post "#{error_path}/mute?application_id=#{application.id}", params: { reason: "a" * 10_001 }

    expect(response.location).to end_with("#{error_path}?application_id=#{application.id}")
  end

  it "goes back to the issue card for an issue URL" do
    send_form("link_issue", { issue_url: url.call(256) })

    expect(response.location).to end_with("#{error_path}#issue-tracking")
  end

  it "says it in every language the dashboard ships" do
    english = nil
    RailsErrorDashboard::I18nStore.available_locales.sort_by { |l| l.to_s == "en" ? 0 : 1 }.each do |locale|
      post "/error_dashboard/locale", params: { locale: locale }
      send_form("mute", { reason: "a" * 10_001 })
      message = flash[:alert]
      send_form("link_issue", { issue_url: url.call(256) })
      single = flash[:alert]

      expect(message).to include("9,979"), "#{locale}: #{message}"
      expect(single).to include("255"), "#{locale}: #{single}"
      expect([ message, single ].join).not_to match(/%\{|translation missing/i)
      english ||= [ message, single ]
      expect([ message, single ] & english).to be_empty, "#{locale} answers in English" unless locale.to_s == "en"
    end
  end

  describe "the forms" do
    let(:fields) do
      get error_path
      Nokogiri::HTML(response.body).css("form[method=post] input[type=text], form[method=post] textarea")
    end

    def limits
      fields.to_h { |field| [ [ field.ancestors("form").first["action"].split("/").last.split("?").first, field["name"] ], field["maxlength"] ] }
    end

    it "stop at the limit of each field" do
      expect(limits).to eq(
        [ "resolve", "resolved_by_name" ] => "255",
        [ "resolve", "resolution_reference" ] => "255",
        [ "resolve", "resolution_comment" ] => "16000",
        [ "assign", "assigned_to" ] => "255",
        [ "snooze", "reason" ] => "9977",
        [ "mute", "muted_by" ] => "255",
        [ "mute", "reason" ] => "9979",
        [ "link_issue", "issue_url" ] => "255"
      )
    end
  end
end
