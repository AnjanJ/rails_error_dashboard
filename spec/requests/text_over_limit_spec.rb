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
    [ "resolve", { resolved_by_name: "Ada" }, :resolution_comment, 16_000, "Resolution notes", text, :resolution_comment ],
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

  # REQ-141 amended: a reference, a link and a dump's note hold what their
  # column holds on this database: 255 on MySQL, any length elsewhere.
  describe "a field held to its column" do
    around do |example|
      dumps = config.enable_diagnostic_dump
      config.enable_diagnostic_dump = true
      example.run
    ensure
      config.enable_diagnostic_dump = dumps
    end

    before { allow(RailsErrorDashboard::Services::DiagnosticDumpGenerator).to receive(:call).and_return({ pid: 1 }) }

    def notes
      RailsErrorDashboard::DiagnosticDump.pluck(:note)
    end

    # As send_form, for the dump too, which belongs to no error.
    def send_any(action, params)
      return send_form(action, params) unless action == "create_diagnostic_dump"

      post "/error_dashboard/errors/create_diagnostic_dump", params: params
    end

    mysql = ENV["DATABASE_URL"].to_s.match?(/mysql|trilogy/)

    [
      [ "resolve", { resolved_by_name: "Ada" }, :resolution_reference, "Reference", text, -> { error.reload.resolution_reference } ],
      [ "link_issue", {}, :issue_url, "Issue URL", url, -> { error.reload.external_issue_url } ],
      [ "create_diagnostic_dump", {}, :note, "Note", text, -> { notes.sole } ]
    ].each do |action, others, field, name, value, kept|
      it "stores #{action}'s #{field} at 255 characters whole" do
        send_any(action, others.merge(field => value.call(255)))

        expect(flash[:alert]).to be_nil
        expect(instance_exec(&kept)).to eq(value.call(255))
      end

      [ 256, 315, 70_000 ].each do |length|
        if mysql
          it "refuses #{action}'s #{field} at #{length} characters, naming the field and its limit" do
            before = stored

            send_any(action, others.merge(field => value.call(length)))

            expect(response).to have_http_status(:found)
            expect(flash[:alert]).to eq("#{name}: the text is too long. The limit is 255 characters. Nothing was saved.")
            expect(flash[:notice]).to be_nil
            expect([ stored, notes ]).to eq([ before, [] ])
          end
        else
          it "stores #{action}'s #{field} at #{length} characters whole" do
            send_any(action, others.merge(field => value.call(length)))

            expect(response).to have_http_status(:found)
            expect(flash[:alert]).to be_nil
            expect(instance_exec(&kept)).to eq(value.call(length))
          end
        end
      end
    end

    # The column says, not the adapter: the same on every database.
    it "reads the limit from the column" do
      error
      column = instance_double(ActiveRecord::ConnectionAdapters::Column, limit: 40)
      logs = RailsErrorDashboard::ErrorLog
      allow(logs).to receive(:columns_hash).and_return(logs.columns_hash.merge("external_issue_url" => column))

      send_form("link_issue", { issue_url: url.call(41) })

      expect(flash[:alert]).to eq("Issue URL: the text is too long. The limit is 40 characters. Nothing was saved.")
      expect(response.location).to end_with("#{error_path}#issue-tracking")
    end

    it "goes back to the dumps page for a dump's note" do
      send_any("create_diagnostic_dump", { note: "a\0b" })

      expect(URI(response.location).path).to eq("/error_dashboard/errors/diagnostic_dumps")
    end

    # A flash is kept in a 4 KB cookie, and this message repeats the link.
    it "says an error is linked already, whatever the length of its link" do
      long = url.call(mysql ? 255 : 70_000)
      error.update_columns(external_issue_url: long)

      send_form("create_issue", {})

      expect(response).to have_http_status(:found)
      expect(flash[:alert]).to start_with("Failed to create issue: Error already has a linked issue: https://github.com/acme/api/issues/7")
    end
  end

  # PostgreSQL refuses a NUL byte in text ("string contains null byte"); the
  # others store one nobody can see. Every database answers the same.
  describe "a NUL byte (hardening-1-0-rc2/REQ-141 amended)" do
    around do |example|
      dumps = config.enable_diagnostic_dump
      config.enable_diagnostic_dump = true
      example.run
    ensure
      config.enable_diagnostic_dump = dumps
    end

    message = ->(name) { "#{name}: the text has a NUL character (an invisible zero byte), which can't be stored or searched for. Nothing was changed. Remove it and try again." }

    [
      [ "mute", {}, :reason, "Reason" ],
      [ "mute", { reason: "noisy" }, :muted_by, "Name" ],
      [ "snooze", { hours: "4" }, :reason, "Reason" ],
      [ "update_status", { status: "in_progress" }, :comment, "Comment" ],
      [ "resolve", {}, :resolved_by_name, "Name" ],
      [ "resolve", { resolved_by_name: "Ada" }, :resolution_comment, "Resolution notes" ],
      [ "resolve", { resolved_by_name: "Ada" }, :resolution_reference, "Reference" ],
      [ "assign", {}, :assigned_to, "Assignee" ],
      [ "link_issue", {}, :issue_url, "Issue URL" ],
      [ "batch_action", { action_type: "mute" }, :reason, "Reason" ],
      [ "batch_action", { action_type: "mute" }, :muted_by, "Name" ],
      [ "batch_action", { action_type: "resolve" }, :resolved_by_name, "Name" ],
      [ "batch_action", { action_type: "resolve" }, :resolution_comment, "Resolution notes" ]
    ].each do |action, others, field, name|
      it "in #{[ action, others[:action_type] ].compact.join(" ")}'s #{field} gets the message, and nothing is stored" do
        before = stored

        send_form(action, others.merge(field => "https://github.com/acme/api/issues/7?a\0b"))

        expect(response).to have_http_status(:found)
        expect(flash[:alert]).to eq(message.call(name))
        expect(flash[:notice]).to be_nil
        expect(stored).to eq(before)
      end
    end

    it "in a diagnostic dump's note gets the message, and no dump is stored" do
      post "/error_dashboard/errors/create_diagnostic_dump", params: { note: "a\0b" }

      expect(flash[:alert]).to eq(message.call("Note"))
      expect(RailsErrorDashboard::DiagnosticDump.count).to eq(0)
    end

    RailsErrorDashboard::ErrorsController::FILTERABLE_PARAMS.each do |filter|
      it "in the list's #{filter} filter drops that filter and says so" do
        others = { unresolved: "false", severity: "high" }.except(filter)

        get "/error_dashboard/errors", params: others.merge(filter => "a\0b")

        expect(response).to have_http_status(:found)
        expect(flash[:alert]).to eq(message.call(filter == :search ? "Search" : "Filter"))
        back = URI(response.location)
        expect(back.path).to eq("/error_dashboard/errors")
        expect(Rack::Utils.parse_query(back.query).symbolize_keys).to eq(others)

        follow_redirect!
        expect(response).to have_http_status(:ok)
      end
    end
  end

  describe "an issue URL whose number or repository is past its column (hardening-1-0-rc2/REQ-141 amended)" do
    largest = ENV["DATABASE_URL"].to_s.match?(/postgres|mysql|trilogy/) ? 2_147_483_647 : 9_223_372_036_854_775_807

    it "stores the largest number the column holds" do
      send_form("link_issue", { issue_url: "https://github.com/acme/api/issues/#{largest}" })

      expect(flash[:alert]).to be_nil
      expect(error.reload.external_issue_number).to eq(largest)
    end

    [ "https://github.com/acme/api/issues/", "https://tracker.example/issues/" ].each do |base|
      [ largest + 1, 10**60 ].each do |number|
        it "refuses #{base}#{number}, naming the largest" do
          before = stored

          send_form("link_issue", { issue_url: "#{base}#{number}" })

          expect(response).to have_http_status(:found)
          expect(flash[:alert]).to eq("Failed to link issue: The issue number is too large. The largest that can be stored is #{largest}")
          expect(stored).to eq(before)
        end
      end
    end

    # external_issue_repo is 255 on every database, its link on MySQL only, so
    # there the link is refused first.
    it "refuses a repository longer than its column" do
      before = stored

      send_form("link_issue", { issue_url: "https://github.com/acme/#{"b" * 251}/issues/7" })

      expect(flash[:alert]).to match(/\A(Failed to link issue: The repository name in the URL|Issue URL: the text) is too long\. The limit is 255 characters/)
      expect(stored).to eq(before)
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

  # reason[]=... is not text, so no limit applied to it and its comment was
  # refused with a 500 (hardening-1-0-rc2/REQ-141).
  [ [ "a" * 20_000 ], { x: "a" * 20_000 } ].each do |nested|
    %w[mute batch_action].each do |action|
      it "#{action} takes a nested #{nested.class} for no reason and no name" do
        send_form(action, { action_type: "mute", reason: nested, muted_by: nested })

        expect(response).to have_http_status(:found)
        expect(flash[:alert]).to be_nil
        expect(error.reload).to have_attributes(muted: true, muted_by: nil, muted_reason: nil)
        expect(comments).to be_empty
      end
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

  it "says it in every language the dashboard ships" do
    english = nil
    RailsErrorDashboard::I18nStore.available_locales.sort_by { |l| l.to_s == "en" ? 0 : 1 }.each do |locale|
      post "/error_dashboard/locale", params: { locale: locale }
      send_form("mute", { reason: "a" * 10_001 })
      message = flash[:alert]
      send_form("resolve", { resolution_comment: "a" * 16_001 })
      single = flash[:alert]
      send_form("mute", { muted_by: "a\0b" })
      nul = flash[:alert]
      send_form("link_issue", { issue_url: "https://github.com/acme/api/issues/#{10**30}" })
      number = flash[:alert]

      expect(message).to include(RailsErrorDashboard::I18nStore.number(9_979, locale: locale)), "#{locale}: #{message}"
      expect(single).to include(RailsErrorDashboard::I18nStore.number(16_000, locale: locale)), "#{locale}: #{single}"
      expect(nul).to include("NUL"), "#{locale}: #{nul}"
      expect(number).to match(/2147483647|9223372036854775807/), "#{locale}: #{number}"
      expect([ message, single, nul, number ].join).not_to match(/%\{|translation missing/i)
      english ||= [ message, single, nul, number ]
      expect([ message, single, nul, number ] & english).to be_empty, "#{locale} answers in English" unless locale.to_s == "en"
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

    # A browser cuts a pasted link at maxlength without a word: Chrome made 315
    # characters 255. The server answers for a reference and a link instead.
    it "stop at the limit of each field, and never cut a reference or a link" do
      expect(limits).to eq(
        [ "resolve", "resolved_by_name" ] => "255",
        [ "resolve", "resolution_reference" ] => nil,
        [ "resolve", "resolution_comment" ] => "16000",
        [ "assign", "assigned_to" ] => "255",
        [ "snooze", "reason" ] => "9977",
        [ "mute", "muted_by" ] => "255",
        [ "mute", "reason" ] => "9979",
        [ "link_issue", "issue_url" ] => nil
      )
    end
  end
end
