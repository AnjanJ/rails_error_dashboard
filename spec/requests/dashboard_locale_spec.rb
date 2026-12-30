# frozen_string_literal: true

require "rails_helper"
require "tmpdir"

# Regression for issue #148: the dashboard rendered Pagy labels in whatever
# language the host app last used.
#
# Pagy keeps its locale in Thread.current[:pagy_locale] and never resets it
# (pagy 43.6.1, modules/i18n/i18n.rb:24-31). A host app that assigns a locale
# per request leaves it on the Puma thread, so a dashboard request landing on a
# recycled thread inherited it — Russian on one refresh, Portuguese on the next.
RSpec.describe "Dashboard locale isolation", type: :request do
  let!(:application) { create(:application) }

  before do
    RailsErrorDashboard.configuration.authenticate_with = -> { true }
    # user_impact only renders its Pagy info line when there are ranked rows,
    # which requires errors attributed to a user.
    create_list(:error_log, 3, :with_user, application: application)
  end

  after do
    RailsErrorDashboard.configuration.authenticate_with = nil
    RailsErrorDashboard.configuration.dashboard_locale = "en"
    Thread.current[:pagy_locale] = nil
  end

  describe "when the host app has left a locale on the thread" do
    it "renders pagination in English rather than the host's locale" do
      Thread.current[:pagy_locale] = "ru"

      get "/error_dashboard/errors/user_impact"

      expect(response).to have_http_status(:ok)
      expect(response.body).to include("Displaying")
      expect(response.body).not_to include("Всего")
    end

    it "restores the host's locale after the request" do
      Thread.current[:pagy_locale] = "ru"

      get "/error_dashboard/errors/user_impact"

      expect(Thread.current[:pagy_locale]).to eq("ru")
    end

    # The previous value must be read from Thread.current, not from
    # Pagy::I18n.locale — the getter coerces nil to "en", so restoring through
    # it would dirty a thread that started clean.
    it "leaves a clean thread clean" do
      Thread.current[:pagy_locale] = nil

      get "/error_dashboard/errors/user_impact"

      expect(Thread.current[:pagy_locale]).to be_nil
    end
  end

  describe "dashboard_locale configuration" do
    it "defaults to English" do
      expect(RailsErrorDashboard.configuration.dashboard_locale).to eq("en")
    end

    it "renders pagination in the configured locale" do
      RailsErrorDashboard.configuration.dashboard_locale = "fr"

      get "/error_dashboard/errors/user_impact"

      expect(response).to have_http_status(:ok)
      expect(response.body).to include("Affichage")
    end

    # To a glob "[eu]" and "{eu}" are patterns: with the gems under such a
    # path no locale was found, and the pager was always in English
    # (hardening-1-0-rc2/REQ-148).
    [ "gems [eu]", "gems {eu}" ].each do |name|
      it "renders pagination in the configured locale with Pagy installed in #{name} (hardening-1-0-rc2/REQ-151)" do
        resolved = RailsErrorDashboard::ErrorsController.resolved_pagy_locales
        Dir.mktmpdir do |parent|
          locales = Pathname(parent).join(name)
          FileUtils.cp_r(Pagy::I18n.pathnames.last, locales)
          allow(Pagy::I18n).to receive(:pathnames).and_return([ locales ])
          resolved.clear
          RailsErrorDashboard.configuration.dashboard_locale = "fr"

          get "/error_dashboard/errors/user_impact"

          expect(response.body).to include("Affichage")
          expect(resolved).to eq("fr" => "fr")
        end
      ensure
        resolved.clear
      end
    end

    # "EN" passes Pagy's LOCALE_PATTERN, finds en.yml, then reads a nil
    # dictionary because the YAML's top-level key is lowercase — raising
    # NoMethodError mid-render on every dashboard page.
    it "accepts a wrong-cased locale without raising" do
      RailsErrorDashboard.configuration.dashboard_locale = "EN"

      get "/error_dashboard/errors/user_impact"

      expect(response).to have_http_status(:ok)
      expect(response.body).to include("Displaying")
    end

    it "falls back to English for a locale Pagy does not ship" do
      RailsErrorDashboard.configuration.dashboard_locale = "not-a-locale"

      get "/error_dashboard/errors/user_impact"

      expect(response).to have_http_status(:ok)
      expect(response.body).to include("Displaying")
    end

    it "falls back to English when set to nil" do
      RailsErrorDashboard.configuration.dashboard_locale = nil

      get "/error_dashboard/errors/user_impact"

      expect(response).to have_http_status(:ok)
      expect(response.body).to include("Displaying")
    end
  end

  # RED's own translations (as opposed to Pagy's pagination labels) render
  # through a private I18n backend and a request-scoped locale. The same
  # leak-prevention properties must hold for both.
  describe "RED's own translation state" do
    # NOTE: asserting Current.locale is nil AFTER a `get` proves nothing —
    # ActiveSupport resets CurrentAttributes between requests, so that holds
    # even with the ensure deleted. These call the around_action directly so
    # the cleanup itself is what is under test.
    let(:controller) { RailsErrorDashboard::ErrorsController.new }

    it "clears the request-scoped locale when the block completes" do
      RailsErrorDashboard::Current.locale = "sentinel"

      controller.send(:with_dashboard_locale) do
        expect(RailsErrorDashboard::Current.locale).to eq("en")
      end

      expect(RailsErrorDashboard::Current.locale).to be_nil
    end

    it "clears the request-scoped locale even when the block raises" do
      expect {
        controller.send(:with_dashboard_locale) { raise "boom" }
      }.to raise_error("boom")

      expect(RailsErrorDashboard::Current.locale).to be_nil
    end

    it "does not strand its locale for a subsequent request on the same thread" do
      # The #148 shape: a value left on a Puma thread that the next request
      # inherits. Two consecutive invocations on one thread, no reset between.
      controller.send(:with_dashboard_locale) { nil }

      expect(RailsErrorDashboard::Current.locale).to be_nil

      observed = nil
      controller.send(:with_dashboard_locale) { observed = RailsErrorDashboard::Current.locale }

      expect(observed).to eq("en")
      expect(RailsErrorDashboard::Current.locale).to be_nil
    end

    it "clears the request-scoped locale across a full request cycle" do
      get "/error_dashboard/errors"

      expect(response).to have_http_status(:ok)
      expect(RailsErrorDashboard::Current.locale).to be_nil
    end

    it "leaves the host app's I18n untouched" do
      before_state = [
        I18n.load_path.dup,
        I18n.available_locales.dup,
        I18n.default_locale,
        I18n.locale
      ]

      get "/error_dashboard/errors"

      expect(response).to have_http_status(:ok)
      expect([ I18n.load_path, I18n.available_locales, I18n.default_locale, I18n.locale ])
        .to eq(before_state)
    end

    it "renders while the host app is in a different locale" do
      original = I18n.locale

      begin
        I18n.locale = :en
        RailsErrorDashboard.configuration.dashboard_locale = "en"

        get "/error_dashboard/errors"

        expect(response).to have_http_status(:ok)
        expect(I18n.locale).to eq(:en)
      ensure
        I18n.locale = original
      end
    end

    it "sets the html lang attribute from the dashboard locale" do
      get "/error_dashboard/errors"

      expect(response.body).to include('<html lang="en"')
    end

    it "renders when the dashboard locale is one Pagy does not ship" do
      # RED's locales and Pagy's are resolved independently. A locale RED can
      # serve but Pagy cannot must still render, with English pagination.
      RailsErrorDashboard.configuration.dashboard_locale = "en"

      get "/error_dashboard/errors/user_impact"

      expect(response).to have_http_status(:ok)
    end
  end

  # hardening-1-0-rc2/REQ-146. A rescue_from handler runs once the
  # around_actions have ended, so the locale they set is gone by then: with "fr"
  # chosen, a 400 page came back in English.
  describe "the error page, with French chosen in the session (hardening-1-0-rc2/REQ-146)" do
    around do |example|
      forgery = ActionController::Base.allow_forgery_protection
      ActionController::Base.allow_forgery_protection = false
      example.run
    ensure
      ActionController::Base.allow_forgery_protection = forgery
    end

    before do
      post "/error_dashboard/locale", params: { locale: "fr" }
      expect(session[:red_locale]).to eq("fr")
    end

    def raise_in_index(exception)
      allow_any_instance_of(RailsErrorDashboard::ErrorsController).to receive(:index).and_raise(exception)
    end

    def french(key)
      text = RailsErrorDashboard::I18nStore.translate(key, locale: "fr")
      expect(text).not_to eq(RailsErrorDashboard::I18nStore.translate(key, locale: "en"))
      ERB::Util.html_escape(text)
    end

    {
      "bad_request" => [ 400, -> { ActionController::BadRequest.new("bad") } ],
      "not_acceptable" => [ 406, -> { ActionController::UnknownFormat.new } ],
      "csrf" => [ 422, -> { ActionController::InvalidAuthenticityToken.new } ]
    }.each do |page, (status, exception)|
      it "renders the #{status} page in French" do
        raise_in_index(exception.call)

        get "/error_dashboard/errors"

        expect(response).to have_http_status(status)
        expect(response.body).to include('<html lang="fr"')
        expect(response.body).to include(french("red.errors_page.#{page}.title"))
        expect(response.body).to include(french("red.errors_page.#{page}.message"))
        expect(response.body).to include(french("red.errors_page.back"))
        # The layout around it, not only the message.
        expect(response.body).to include(french("red.navbar.search_placeholder"))
      end
    end

    it "renders the 404 page in French" do
      get "/error_dashboard/errors/999999999"

      expect(response).to have_http_status(:not_found)
      expect(response.body).to include('<html lang="fr"')
      expect(response.body).to include(french("red.errors_page.not_found.title"))
      expect(response.body).to include(french("red.errors_page.not_found.message"))
      expect(response.body).to include(french("red.errors_page.back"))
    end

    it "renders the 500 page in French, with the exception's own message as it is" do
      raise_in_index(RuntimeError.new("boom"))

      get "/error_dashboard/errors"

      expect(response).to have_http_status(:internal_server_error)
      expect(response.body).to include('<html lang="fr"')
      expect(response.body).to include(french("red.errors_page.internal_error.title"))
      expect(response.body).to include(french("red.errors_page.internal_error.message"))
      expect(response.body).to include(french("red.errors_page.back"))
      expect(response.body).to include("boom")
    end

    it "has its own wording for the error pages in every shipped language" do
      store = RailsErrorDashboard::I18nStore
      keys = %w[internal_error.title internal_error.message not_found.title not_found.message back]
      untranslated = (store.available_locales.map(&:to_s) - [ "en" ]).product(keys).select do |locale, key|
        text = store.translate("red.errors_page.#{key}", locale: locale)
        text.blank? || text == store.translate("red.errors_page.#{key}", locale: "en")
      end

      expect(untranslated).to eq([])
    end

    it "keeps the page in the configured language when the session holds none" do
      reset!
      RailsErrorDashboard.configuration.dashboard_locale = "de"
      raise_in_index(ActionController::BadRequest.new("bad"))

      get "/error_dashboard/errors"

      expect(response).to have_http_status(:bad_request)
      expect(response.body).to include('<html lang="de"')
    end

    it "does not read the session of a caller who has not authenticated" do
      RailsErrorDashboard.configuration.authenticate_with = nil
      allow(ActiveSupport::SecurityUtils).to receive(:secure_compare).and_raise(RuntimeError, "boom before auth")
      expect_any_instance_of(RailsErrorDashboard::ErrorsController).not_to receive(:session_locale)

      get "/error_dashboard/errors",
        headers: { "HTTP_AUTHORIZATION" => ActionController::HttpAuthentication::Basic.encode_credentials("a", "b") }

      expect(response).to have_http_status(:internal_server_error)
      expect(response.media_type).to eq("text/plain")
    end

    it "leaves the host's I18n and Pagy locales alone, while it renders and after" do
      Thread.current[:pagy_locale] = "ru"
      raise_in_index(ActionController::BadRequest.new("bad"))
      during = after = nil
      allow_any_instance_of(RailsErrorDashboard::ErrorsController)
        .to receive(:render_error_page).and_wrap_original do |original, *args, **options|
          during = [ RailsErrorDashboard::Current.locale, I18n.locale ]
          original.call(*args, **options)
        end

      # Set here, not read: a leak from an earlier example would be compared
      # with itself.
      I18n.with_locale(:de) do
        get "/error_dashboard/errors"
        after = I18n.locale
      end

      expect(during).to eq([ "fr", :de ])
      expect(after).to eq(:de)
      expect(Thread.current[:pagy_locale]).to eq("ru")
    end

    # Called directly, as above: ActiveSupport resets Current between requests,
    # which would hide a locale the handler left behind.
    it "clears RED's locale once the handler ends, and when the handler raises" do
      Thread.current[:pagy_locale] = "ru"
      controller = RailsErrorDashboard::ErrorsController.new
      controller.instance_variable_set(:@dashboard_authenticated, true)
      seen = []
      allow(controller).to receive(:session).and_return({ red_locale: "fr" })
      allow(controller).to receive(:request).and_return(double(request_method: "GET", method: "GET", path: "/"))
      allow(controller).to receive(:render_dashboard_error) { seen << RailsErrorDashboard::Current.locale }

      exception = ActionController::BadRequest.new("bad")
      expect(controller.send(:rescue_with_handler, exception)).to eq(exception)
      expect(RailsErrorDashboard::Current.locale).to be_nil
      expect(Thread.current[:pagy_locale]).to eq("ru")

      allow(controller).to receive(:render_dashboard_error) do
        seen << RailsErrorDashboard::Current.locale
        raise "render failed"
      end
      expect { controller.send(:rescue_with_handler, exception) }.to raise_error("render failed")
      expect(RailsErrorDashboard::Current.locale).to be_nil
      expect(Thread.current[:pagy_locale]).to eq("ru")
      expect(seen).to eq([ "fr", "fr" ])
    end
  end

  # hardening-1-0-rc2/REQ-146. The pager read the configured language only, so a
  # page in the language the user chose had English pagination.
  describe "the pager, with a language chosen in the session (hardening-1-0-rc2/REQ-146)" do
    around do |example|
      forgery = ActionController::Base.allow_forgery_protection
      ActionController::Base.allow_forgery_protection = false
      example.run
    ensure
      ActionController::Base.allow_forgery_protection = forgery
    end

    def choose(locale)
      post "/error_dashboard/locale", params: { locale: locale }
      expect(session[:red_locale]).to eq(locale)
    end

    it "follows the session, not the configured language" do
      RailsErrorDashboard.configuration.dashboard_locale = "en"
      choose("fr")

      get "/error_dashboard/errors/user_impact"

      expect(response.body).to include('<html lang="fr"')
      expect(response.body).to include("Affichage")
      expect(response.body).not_to include("Displaying")
    end

    it "is English when the session says English and the configuration does not" do
      RailsErrorDashboard.configuration.dashboard_locale = "fr"
      choose("en")

      get "/error_dashboard/errors/user_impact"

      expect(response.body).to include("Displaying")
      expect(response.body).not_to include("Affichage")
    end

    it "restores the host's Pagy locale after the request" do
      choose("fr")
      Thread.current[:pagy_locale] = "ru"

      get "/error_dashboard/errors/user_impact"

      expect(response.body).to include("Affichage")
      expect(Thread.current[:pagy_locale]).to eq("ru")
    end

    it "has a dictionary for every language the picker offers" do
      controller = RailsErrorDashboard::ErrorsController.new
      locales = RailsErrorDashboard::I18nStore.available_locales.map(&:to_s)

      resolved = locales.map do |locale|
        allow(controller).to receive(:session).and_return({ red_locale: locale })
        controller.send(:dashboard_pagy_locale)
      end

      expect(resolved).to eq(locales)
    end

    # Pagy ships languages RED does not; a host that configured one keeps it.
    it "keeps a configured language only Pagy ships when the session holds none" do
      RailsErrorDashboard.configuration.dashboard_locale = "nl"
      controller = RailsErrorDashboard::ErrorsController.new
      allow(controller).to receive(:session).and_return({})

      expect(controller.send(:dashboard_pagy_locale)).to eq("nl")
    end
  end
end
