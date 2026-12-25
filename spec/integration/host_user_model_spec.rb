# frozen_string_literal: true

require "rails_helper"
require "open3"
require "json"

# hardening-1-0-rc2/REQ-104. An error's `user` is the host's user: a row of
# the model named in config.user_model, whatever it is called, or of ::User
# when the setting is unset. Where there is no such model `user` is nil, and
# asking for it never raises.
#
# Before: the association was defined only where a ::User constant existed,
# and the override that gave it config.user_model's class was defined after
# the association, so it never ran. In a host with no ::User, the Slack
# payload called `error_log.user`, raised NoMethodError for every error with
# a user id, and the alert was not sent.
RSpec.describe "The host's user model" do
  HOST_USER_PROBE = File.expand_path("../fixtures/host_user_model_probe.rb", __dir__)

  # The probe's report for one boot of the dummy app, in a process of its own.
  def probe(mode)
    env = { "DATABASE_URL" => nil, "RAILS_ENV" => "test" }
    output, status = Bundler.with_original_env { Open3.capture2e(env, RbConfig.ruby, "-S", "bundle", "exec", "ruby", HOST_USER_PROBE, mode) }
    raise "the #{mode} probe failed:\n#{output.lines.last(15).join}" unless status.success?

    JSON.parse(output.lines.last)
  end

  describe "in an app booted as each kind of host" do
    before(:all) { @reports = %w[named user missing].index_with { |mode| probe(mode) } }

    it "is the model named in config.user_model, whatever it is called" do
      expect(@reports["named"]).to include(
        "user_model" => "HostAccount", "association" => "::HostAccount", "occurrence_association" => "::HostAccount",
        "user" => "HostAccount", "user_is_the_row" => true, "user_email" => "ada@example.com",
        "occurrence_user" => "HostAccount"
      )
      expect(@reports["named"]["slack_user_field"]).to include("ada@example.com")
    end

    it "is ::User when the setting is left unset" do
      expect(@reports["user"]).to include(
        "user_model" => nil, "association" => "::User", "occurrence_association" => "::User",
        "user" => "User", "user_is_the_row" => true, "user_email" => "ada@example.com", "occurrence_user" => "User"
      )
      expect(@reports["user"]["slack_user_field"]).to include("ada@example.com")
    end

    it "is nil, and nothing raises, when the setting names a class the host doesn't have" do
      expect(@reports["missing"]).to include(
        "user_model" => "GhostUser", "association" => nil, "occurrence_association" => nil,
        "user" => nil, "user_email" => nil, "occurrence_user" => nil
      )
      expect(@reports["missing"]["slack_user_field"]).to match(/User #\d+/)
    end
  end

  # This process is a fourth kind of host: the dummy app has no user model at
  # all, and config.user_model is unset.
  describe "in a host with no user model" do
    let(:error) { RailsErrorDashboard::ErrorLog.find(create(:error_log, user_id: 42).id) }
    let(:slack) { RailsErrorDashboard::Services::SlackPayloadBuilder }

    it "has no user and no e-mail for an error, and none for an occurrence" do
      occurrence = RailsErrorDashboard::ErrorOccurrence.create!(error_log: error, occurred_at: Time.current, user_id: 42)

      expect(error.user).to be_nil
      expect(error.user_email).to be_nil
      expect(occurrence.user).to be_nil
    end

    it "builds the Slack alert for an error with a user id, naming the id" do
      payload = slack.call(error)

      expect(payload.to_json).to include("User #42")
    end

    it "shows the user's id on the error page" do
      RailsErrorDashboard.configuration.authenticate_with = -> { true }

      get "/error_dashboard/errors/#{error.id}"

      expect(response).to have_http_status(:ok)
      expect(response.body).to include("User ID: 42")
    ensure
      RailsErrorDashboard.reset_configuration!
    end
  end

  # The same definition, run on a class of its own so each host shape can be
  # tried in this process.
  describe "belongs_to_host_user" do
    let(:config) { RailsErrorDashboard.configuration }
    let(:application) { create(:application, name: "grace") }
    let(:row) { create(:error_log, user_id: application.id) }

    after do
      RailsErrorDashboard.reset_configuration!
      # The classes made here are not RED's models or a host's: take them out
      # of `descendants`, which other code and other examples walk.
      ActiveSupport::DescendantsTracker.clear(@made) if @made
    end

    # A host's Active Record model, over a table this database has.
    def host_model(&body)
      made(Class.new(ActiveRecord::Base) do
        self.table_name = "rails_error_dashboard_applications"
        class_eval(&body) if body
      end)
    end

    # An ErrorLog class that defined its user as the host is now.
    def error_class
      stub_const("HostShapedErrorLog", made(Class.new(RailsErrorDashboard::ErrorLog))).tap(&:belongs_to_host_user)
    end

    def made(klass)
      (@made ||= []) << klass
      klass
    end

    it "gives the host's row and its e-mail" do
      stub_const("HostMember", host_model { def email = "#{name}@example.com" })
      config.user_model = "HostMember"

      error = error_class.find(row.id)

      expect(error.user).to be_a(HostMember).and have_attributes(id: application.id)
      expect(error.user_email).to eq("grace@example.com")
      expect(RailsErrorDashboard::Services::SlackPayloadBuilder.call(error).to_json).to include("grace@example.com")
    end

    it "gives no e-mail, and raises nothing, for a model that has none" do
      stub_const("HostMember", host_model)
      config.user_model = "HostMember"

      error = error_class.find(row.id)

      expect(error.user).to be_a(HostMember)
      expect(error.user_email).to be_nil
      expect(RailsErrorDashboard::Services::SlackPayloadBuilder.call(error).to_json).to include("User ##{application.id}")
    end

    it "gives no e-mail, and raises nothing, when the model's e-mail raises" do
      stub_const("HostMember", host_model { def email = raise(ArgumentError, "decryption failed") })
      config.user_model = "HostMember"

      expect(error_class.find(row.id).user_email).to be_nil
    end

    it "gives no user for a class that is not an Active Record model" do
      stub_const("HostMember", HostUserDouble.build(application.id => "grace@example.com"))
      config.user_model = "HostMember"

      error = error_class.find(row.id)

      expect(error.user).to be_nil
      expect(error.class.reflect_on_association(:user)).to be_nil
    end

    it "does not take RED's guess at a model: an Account is not a user" do
      stub_const("Account", host_model { def email = "#{name}@example.com" })
      allow(RailsErrorDashboard::Helpers::UserModelDetector).to receive(:detect_user_model).and_return("Account")

      expect(error_class.find(row.id).user).to be_nil
    end
  end

  it "has no second definition left in ErrorLog that is never reached" do
    expect(RailsErrorDashboard::ErrorLog.singleton_methods(false)).not_to include(:belongs_to)
  end
end
