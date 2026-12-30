module RailsErrorDashboard
  class ApplicationController < ActionController::Base
    # Authenticate EVERY dashboard controller, not just the ones that remember
    # to ask. This filter used to live on ErrorsController, which meant a new
    # controller inherited no protection at all — LocalesController (the P5-T1
    # language picker) shipped unauthenticated for exactly that reason, and an
    # unauthenticated POST reached controller code and 500'd instead of being
    # refused with a 401.
    #
    # Declaring it here inverts the default: a controller is protected unless
    # it explicitly opts out with skip_before_action, which is a visible,
    # reviewable act rather than an omission nobody notices.
    #
    # Prepended so it runs before the CSRF check. A host app with
    # default_protect_from_forgery registers verify_authenticity_token on
    # ActionController::Base, ahead of anything declared here; an unauthenticated
    # POST was then answered about its token (and by the error renderer) instead
    # of with a 401.
    prepend_before_action :authenticate_dashboard_user!

    include Pagy::Method

    # Enable features that are disabled in API-only mode
    # These are ONLY enabled for Error Dashboard routes, not the entire app
    include ActionController::Cookies
    include ActionController::Flash
    include ActionController::RequestForgeryProtection

    # red_t for flash messages. Not the view helper — that html-escapes, and a
    # flash string is escaped again when the layout renders it.
    include Translation

    layout "rails_error_dashboard"

    protect_from_forgery with: :exception

    # The dashboard's views carry hundreds of inline style attributes. Under a
    # host policy, this request's copy of it allows them, and only them:
    # style-src-attr covers attributes, not <style> elements or scripts, and
    # pages outside the dashboard keep the host's policy as it is. With no host
    # policy, nothing is added: Rails' block would otherwise start one from
    # nothing (current_content_security_policy).
    content_security_policy(if: -> { request.content_security_policy }) do |policy|
      policy.style_src_attr :unsafe_inline
    end

    # The dashboard is RED's own work: what a page reads is not the host's
    # activity, and leaves no breadcrumb (hardening-1-0-rc2/REQ-121). First of
    # the around_actions, and after authentication, whose lambda is host code.
    around_action :without_breadcrumbs

    # Render pagination in the dashboard's own locale, not the host app's.
    #
    # Pagy stores its locale in Thread.current[:pagy_locale] and never resets it
    # (pagy 43.6.1, modules/i18n/i18n.rb:24-31 — the "for the duration of a single
    # request" comment is aspirational; nothing in the gem enforces it). A host app
    # that sets a per-request locale leaves that value on the Puma thread, so a
    # dashboard request landing on a recycled thread inherits whatever language the
    # host last used — Russian on one refresh, Portuguese on the next (issue #148).
    around_action :with_dashboard_locale

    # CRITICAL: Ensure dashboard errors never break the app
    # Catch all exceptions and render user-friendly error page
    # NOTE: rescue_from is checked in reverse declaration order (last = highest priority).
    # The generic handler must be declared FIRST so specific handlers below take precedence.
    rescue_from StandardError do |exception|
      # Log the error for debugging
      Rails.logger.error("[RailsErrorDashboard] Dashboard controller error: #{exception.class} - #{exception.message}")
      Rails.logger.error("[RailsErrorDashboard] Request: #{request.path} (#{request.method})")
      # filtered_parameters, not params.inspect: the host app's filter_parameters
      # must apply to the dashboard's log lines too.
      Rails.logger.error("[RailsErrorDashboard] Params: #{request.filtered_parameters.inspect}")
      Rails.logger.error("[RailsErrorDashboard] Backtrace: #{exception.backtrace.first(10).join("\n")}") if exception.backtrace

      render_dashboard_error(
        icon: "bi-exclamation-triangle",
        icon_style: "background: var(--status-warning-bg); color: var(--status-warning);",
        title: red_t("red.errors_page.internal_error.title"),
        message: red_t("red.errors_page.internal_error.message"),
        detail: exception.message,
        status: :internal_server_error
      )
    end

    # Handle record not found — return 404 instead of 500
    rescue_from ActiveRecord::RecordNotFound do |exception|
      Rails.logger.warn("[RailsErrorDashboard] Record not found: #{exception.message}")

      render_dashboard_error(
        icon: "bi-search",
        title: red_t("red.errors_page.not_found.title"),
        message: red_t("red.errors_page.not_found.message"),
        detail: exception.message,
        status: :not_found
      )
    end

    # Client mistakes are not dashboard failures. Without these, the catch-all
    # above answered 500 "Something went wrong" for an expired CSRF token, which
    # is both the wrong status and the wrong advice. One warn line each, and no
    # parameters: a rejected form post is exactly where a secret would be.
    rescue_from ActionController::ParameterMissing, ActionController::BadRequest do |exception|
      Rails.logger.warn("[RailsErrorDashboard] Bad request: #{exception.class} on #{request.method} #{request.path}")

      render_dashboard_error(
        icon: "bi-x-octagon",
        title: red_t("red.errors_page.bad_request.title"),
        message: red_t("red.errors_page.bad_request.message"),
        status: :bad_request
      )
    end

    rescue_from ActionController::UnknownFormat do |exception|
      Rails.logger.warn("[RailsErrorDashboard] Unknown format: #{exception.class} on #{request.method} #{request.path}")

      render_dashboard_error(
        icon: "bi-file-earmark-x",
        title: red_t("red.errors_page.not_acceptable.title"),
        message: red_t("red.errors_page.not_acceptable.message"),
        status: :not_acceptable
      )
    end

    rescue_from ActionController::InvalidAuthenticityToken do |exception|
      Rails.logger.warn("[RailsErrorDashboard] CSRF token rejected: #{exception.class} on #{request.method} #{request.path}")

      render_dashboard_error(
        icon: "bi-shield-exclamation",
        title: red_t("red.errors_page.csrf.title"),
        message: red_t("red.errors_page.csrf.message"),
        # Numeric: Rack renamed the symbol (:unprocessable_entity is deprecated,
        # :unprocessable_content is unknown to Rack 2.2, which Rails 7.2 to 8.1 allow).
        status: 422
      )
    end

    # Handle Pagy pagination errors — redirect to page 1, preserving filters.
    # Drop both :page and :per_page from the preserved query string. Either can
    # trigger the rescue (page out of range, per_page negative or non-numeric);
    # carrying them into the redirect would loop the user right back into the
    # same error.
    rescue_from Pagy::RangeError, Pagy::OptionError do |exception|
      Rails.logger.warn("[RailsErrorDashboard] Pagination error: #{exception.message}")
      preserved = request.query_parameters.except("page", :page, "per_page", :per_page)
      target = preserved.any? ? "#{request.path}?#{preserved.to_query}" : request.path
      redirect_to target, status: :see_other
    end

    # The two calls <% cache %> makes. A store that raises is a miss here too:
    # the fragment is rendered and the page answers (hardening-1-0-rc2/REQ-138).
    # Public, as Rails' own are: the view calls them.
    def read_fragment(key, options = nil)
      Services::DashboardCache.guard("fragment read") { super }
    end

    def write_fragment(key, content, options = nil)
      Services::DashboardCache.guard("fragment write", content) { super }
    end

    DEFAULT_PER_PAGE = 25
    MAX_PER_PAGE = 100

    private

    def without_breadcrumbs(&action)
      Services::BreadcrumbCollector.without_trail(&action)
    end

    # Set the dashboard's locale for this request and restore whatever was
    # there before.
    #
    # Three details are load-bearing:
    #
    # 1. The previous value is read from Thread.current directly, NOT from
    #    Pagy::I18n.locale. The getter coerces nil to "en", so restoring through
    #    it would stamp "en" onto a thread that started clean — making the
    #    dashboard a source of the very leak it is fixing.
    # 2. around_action + ensure, not before_action. A before_action would strand
    #    the dashboard's locale on the thread for the host app's next request.
    #    The rescue_from handlers above run after that ensure, so
    #    rescue_with_handler sets the locale again around them.
    # 3. RED's own locale is set on RailsErrorDashboard::Current, NOT via
    #    I18n.with_locale. RED translates through a private backend
    #    (I18nStore); touching the host's I18n.locale would mutate host global
    #    state for no benefit and re-introduce exactly the coupling #148 removed.
    #
    # Pagy's locale and RED's follow the same choice, the session's and then the
    # configured one, but are resolved independently: they ship different
    # dictionaries, so a locale RED can serve but Pagy cannot must still render
    # the UI translated, with English pagination, rather than raising.
    def with_dashboard_locale
      previous_pagy = Thread.current[:pagy_locale]
      Pagy::I18n.locale = dashboard_pagy_locale
      Current.locale = dashboard_locale
      yield
    ensure
      Thread.current[:pagy_locale] = previous_pagy
      Current.locale = nil
    end

    # Rails calls this once the around_actions have ended, so the error page had
    # lost the session's language (hardening-1-0-rc2/REQ-146). Around the handler,
    # not the render: the handlers translate their titles before they render.
    # A caller who has not authenticated gets one plain line, and their session
    # is not read for it: a host's session store may be a database.
    def rescue_with_handler(exception)
      return super unless @dashboard_authenticated

      with_dashboard_locale { super }
    end

    # The locale RED renders its own strings in. Resolved against the locales
    # RED ships (not Pagy's), and never raises.
    #
    # Precedence (P5-T1 REQ-3): session -> config.dashboard_locale -> "en".
    # The session half is applied here and the rest by locale_or_default, which
    # validates whatever it is given against the locales RED actually ships.
    # Assigning Current.locale only when the session holds a usable value keeps
    # an empty session from overriding the configured default.
    def dashboard_locale
      Current.locale = session_locale
      Current.locale_or_default
    rescue StandardError
      I18nStore::DEFAULT_LOCALE
    end

    # The user's picked locale, or nil.
    #
    # Returns nil rather than raising for every way this can go wrong: no
    # session at all (an API-only host where the engine's session middleware
    # did not take effect — REQ-7), or a tampered value (REQ-6). A garbage
    # value is not merely ignored but CLEARED, so a session poisoned once does
    # not cost a lookup on every subsequent request.
    #
    # #available? is total for any input, including an Array or a Hash, so no
    # type check is needed before it.
    def session_locale
      stored = session[:red_locale]
      return nil if stored.nil?
      return I18nStore.resolve(stored) if I18nStore.available?(stored)

      session.delete(:red_locale)
      nil
    rescue StandardError
      nil
    end

    # The session's language, then the configured one, then English, as
    # dashboard_locale above. The configured one is read raw, not through RED's
    # locales: Pagy ships languages RED does not.
    def dashboard_pagy_locale
      wanted = (session_locale || RailsErrorDashboard.configuration.dashboard_locale).to_s.strip
      return "en" if wanted.empty?

      self.class.resolved_pagy_locales[wanted] ||= resolve_pagy_locale(wanted)
    rescue StandardError
      "en"
    end

    # Pagy looks its dictionary up by exact filename AND by an exact top-level
    # key inside that YAML, so "EN" finds en.yml but then reads a nil dictionary
    # and raises mid-render. Match the shipped filenames case-insensitively and
    # fall back to English for anything Pagy cannot serve.
    def resolve_pagy_locale(wanted)
      # base: takes the directory as it is; in the pattern, a [ or { in the
      # gem's path would be read as one (hardening-1-0-rc2/REQ-148).
      available = Pagy::I18n.pathnames.flat_map { |dir| Dir.glob("*.yml", base: dir) }
                              .map { |name| File.basename(name, ".yml") }
      available.find { |locale| locale.casecmp?(wanted) } || "en"
    end

    def self.resolved_pagy_locales
      @resolved_pagy_locales ||= {}
    end

    # Page size for every paginated action. Only the upper bound is enforced
    # here: a value Pagy would reject (0, a negative number, a Hash) is passed
    # on so that it does and the rescue above redirects, as it always has.
    #
    # Strings are read the way Pagy reads them, with to_i, so the cap sees the
    # same number Pagy would use: Integer() refused "150.5" and "0999" and the
    # raw string went through, where Pagy's to_i made them 150 and 999.
    def per_page_param
      raw = params[:per_page]
      return DEFAULT_PER_PAGE if raw.blank?

      value = raw.is_a?(String) ? raw.to_i : raw
      value.is_a?(Integer) && value > MAX_PER_PAGE ? MAX_PER_PAGE : value
    end

    # The named query-string keys as a symbol-keyed Hash of their String values.
    #
    # Not params.permit: permit judges every key in the request, so a stray
    # utm_source, or the `page` and `locale` the dashboard itself appends, was
    # an "unpermitted parameter" on every index request. Under the default
    # that is a log line; in a host with action_on_unpermitted_parameters =
    # :raise it was a 500 on the errors page. Picking the keys we want and
    # keeping only scalar values does what permit was meant to do here without
    # passing judgement on the rest of the request.
    #
    # @param keys [Array<Symbol>]
    # @return [Hash{Symbol => String}]
    def scalar_params(keys)
      keys.each_with_object({}) do |key, hash|
        value = params[key]
        hash[key] = value if value.is_a?(String)
      end
    end
    helper_method :scalar_params

    def render_dashboard_error(icon:, title:, message:, detail: nil, icon_style: nil, status: :internal_server_error)
      # The styled page runs queries and names the host app's applications. A
      # caller who has not authenticated gets the title and nothing else: no
      # layout, no queries, and no exception detail.
      unless @dashboard_authenticated
        render plain: title, status: status
        return
      end

      # A rescue_from handler runs once the around_actions have ended.
      without_breadcrumbs { render_error_page(icon: icon, title: title, message: message, detail: detail, icon_style: icon_style, status: status) }
    end

    def render_error_page(icon:, title:, message:, detail:, icon_style:, status:)
      set_common_view_variables
      error_html = <<~ERB
        <div class="red-empty-state" style="margin-top: var(--space-6);">
          <div class="red-empty-state-icon"#{icon_style ? " style=\"#{icon_style}\"" : ""}><i class="bi #{icon}"></i></div>
          <div class="red-empty-state-title">#{ERB::Util.html_escape(title)}</div>
          <div class="red-empty-state-message">#{ERB::Util.html_escape(message)}</div>
          #{"<div style=\"font-size: 12px; color: var(--text-tertiary); margin-top: var(--space-2); font-family: var(--font-mono);\">" + ERB::Util.html_escape(detail) + "</div>" if detail}
          <a href="#{errors_path}" class="red-empty-state-cta" style="margin-top: var(--space-4);"><i class="bi bi-arrow-left"></i> #{ERB::Util.html_escape(red_t("red.errors_page.back"))}</a>
        </div>
      ERB
      render html: error_html.html_safe, status: status, layout: "rails_error_dashboard"
    end

    def set_common_view_variables
      @applications = Application.ordered_by_name.pluck(:name, :id) rescue []
      @default_credentials_warning = RailsErrorDashboard.configuration.default_credentials? rescue false
      # Only query when a before_action (e.g. ErrorsController#load_storm_banner)
      # hasn't already loaded it this request — the error renderer runs after
      # those callbacks, so reuse their result instead of querying a second time.
      # Tracked by a flag rather than the value, since the common case is nil.
      @storm_banner_event = Queries::StormHistory.banner_event unless @storm_banner_loaded
    end

    def authenticate_dashboard_user!
      auth_lambda = RailsErrorDashboard.configuration.authenticate_with

      if auth_lambda
        authenticate_with_lambda(auth_lambda)
      else
        authenticate_with_basic_auth
      end

      # performed? means a 401/403 (or a redirect from the host's lambda) has
      # already been rendered. Read by render_dashboard_error.
      @dashboard_authenticated = !performed?
    end

    def authenticate_with_lambda(auth_lambda)
      authorized = begin
        instance_exec(&auth_lambda)
      rescue => e
        Rails.logger.error(
          "[RailsErrorDashboard] authenticate_with lambda raised #{e.class}: #{e.message}"
        )
        false
      end

      return if performed?

      unless authorized
        render plain: "Access Denied", status: :forbidden
      end
    end

    def authenticate_with_basic_auth
      authenticate_or_request_with_http_basic do |username, password|
        # A Basic header need not decode to "user:pass": with no colon the
        # password is nil, with nothing decodable both are. secure_compare
        # raises on nil, which used to surface as a 500 rendered by the
        # dashboard's own error page. A malformed header is a failed login.
        next false if username.nil? || password.nil?

        # A credential configured as nil must deny everyone. Coercing it with
        # to_s would make it equal to an empty login ("Basic Og==" is ":").
        expected_username = RailsErrorDashboard.configuration.dashboard_username
        expected_password = RailsErrorDashboard.configuration.dashboard_password
        next false if expected_username.nil? || expected_password.nil?

        # A blank credential must deny everyone too: "" would equal an empty login.
        next false if RailsErrorDashboard::Configuration.blank_credential?(expected_username) ||
                      RailsErrorDashboard::Configuration.blank_credential?(expected_password)

        # The boot check refuses the published credentials outside development
        # and test, but it is skipped while SECRET_KEY_BASE_DUMMY is set. Refuse
        # them here as well, so that variable left set at runtime reopens nothing.
        next false if RailsErrorDashboard.configuration.refuse_default_credentials?

        # Non-short-circuit & on purpose: both comparisons always run, so the
        # response time does not reveal which half was wrong.
        ActiveSupport::SecurityUtils.secure_compare(username.to_s, expected_username.to_s) &
          ActiveSupport::SecurityUtils.secure_compare(password.to_s, expected_password.to_s)
      end
    end
  end
end
