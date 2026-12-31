module RailsErrorDashboard
  # View-layer entry point for RED's translations.
  #
  # The helper is deliberately named red_t, not t. Two reasons:
  #
  #   1. Overriding `t` in an engine helper risks colliding with the host app's
  #      own helpers and with Rails' built-in translate, which has lazy-lookup
  #      behaviour ("t('.title')") that RED's private backend does not provide.
  #   2. An explicit name makes every translated site greppable — worth a lot
  #      when the remaining ~1,600 strings get extracted a page at a time.
  module I18nHelper
    # red_js_t needs escape_javascript. In a request the controller mixes every
    # engine helper into one view context, so it happens to be there — but that
    # is incidental, and it is absent in a type: :helper spec or anywhere this
    # module is included on its own. Include it explicitly rather than depend on
    # the ambient context; the same fix P2-T11 applied to the T10 helpers.
    include ActionView::Helpers::JavaScriptHelper
    # Translate a key in the current request's locale.
    #
    # Output is HTML-escaped unless the key ends in _html, matching Rails'
    # convention. Escaping happens here rather than in I18nStore because it is
    # a view concern — mailers' text parts and JS payloads must not be escaped.
    #
    # @param key [String, Symbol] e.g. "red.nav.errors"
    # @return [String] never nil, never raises
    def red_t(key, **options)
      value = I18nStore.translate(key, locale: red_locale, **options)

      if key.to_s.end_with?("_html")
        value.html_safe
      else
        ERB::Util.html_escape(value)
      end
    rescue StandardError
      ""
    end

    # Pluralized translation. Selects the plural form from +count+ using the
    # locale's CLDR rules, so it handles languages with more than English's
    # two forms.
    #
    # Always use this rather than a ternary on "s" — an English binary plural
    # is wrong in most languages, and several have no plural distinction at all.
    #
    # @param count [Integer] drives form selection and is available as %{count}
    def red_tp(key, count:, **options)
      red_t(key, count: count, **options)
    end

    # A number as the dashboard's locale writes it: 1234 is "1,234" or "1.234",
    # 12.5 is "12.5" or "12,5". Use this, never number_with_delimiter, which
    # follows the host's locale and calls the host's I18n backend. A count
    # passed to red_t as %{count}, or a number with decimals, needs neither: the
    # store writes it the same way. Not for CSS or an aria-value*: those are read
    # by machines.
    #
    # @param precision [Integer, nil] decimals to write, or as many as it has
    # @return [String] anything but a number as its own text; never raises
    def red_number(value, precision: nil)
      I18nStore.number(value, locale: red_locale, precision: precision)
    end

    SIZE_UNITS = %w[kb mb gb tb pb eb].freeze

    # A size in bytes, "1.5 GB": three significant digits, as Rails'
    # number_to_human_size writes it, from RED's own locale data. That helper
    # reads the host's locale through the host's I18n backend.
    #
    # @return [String] "" for nil; never raises
    def red_size(bytes)
      return "" if bytes.nil?

      size = bytes.to_i
      return red_tp("red.number.size.bytes", count: size) if size.abs < 1024

      power = 1
      power += 1 while power < SIZE_UNITS.size && size.abs >= 1024**(power + 1)
      value = size / (1024.0**power)
      value = value.round(3 - value.abs.to_i.to_s.length)
      value = value.to_i if value == value.to_i
      red_t("red.number.size.#{SIZE_UNITS[power - 1]}", value: red_number(value))
    rescue StandardError
      bytes.to_s
    end

    # "3 hours ago", in the words and at the thresholds the browser uses when
    # it writes the same time again (formatRelativeTime in the layout). Rails'
    # time_ago_in_words reads the host's locale through the host's backend, and
    # one that raises took 16 of RED's pages with it.
    #
    # @param time [Time]
    # @return [String] HTML-escaped; never raises
    def red_time_ago(time)
      seconds = [ (Time.current - time.to_time).floor, 0 ].max
      days = seconds / 86_400
      unit, count =
        if seconds < 60 then [ "seconds", seconds ]
        elsif seconds < 3_600 then [ "minutes", seconds / 60 ]
        elsif days < 1 then [ "hours", seconds / 3_600 ]
        elsif days < 30 then [ "days", days ]
        elsif days < 360 then [ "months", days / 30 ]
        else [ "years", days / 365 ]
        end

      # 360 to 364 days are twelve months of thirty and not yet a year.
      red_t("red.time.ago", duration: red_duration_part(unit, [ count, 1 ].max))
    rescue StandardError
      ""
    end

    # "1 hour, 3 minutes, 20 seconds": every part that isn't zero.
    #
    # @param seconds [Numeric]
    # @return [String] HTML-escaped; never raises
    def red_duration(seconds)
      left = [ seconds.to_i, 0 ].max
      parts = { "days" => 86_400, "hours" => 3_600, "minutes" => 60, "seconds" => 1 }.filter_map do |unit, length|
        count, left = left.divmod(length)
        red_duration_part(unit, count) if count.positive?
      end
      parts = [ red_duration_part("seconds", 0) ] if parts.empty?

      ERB::Util.html_escape(parts.join(I18nStore.translate("red.time.duration_separator", locale: red_locale)))
    rescue StandardError
      ""
    end

    # "3 hours". The browser's own strings, which already have the plural forms
    # of every language.
    def red_duration_part(unit, count)
      I18nStore.translate("red.js.duration.#{unit}", locale: red_locale, count: count)
    end

    # The locale this render should use.
    #
    # An explicit @red_locale wins over Current. Mailer and notification
    # templates render outside the dashboard's around_action: there is no
    # request, so Current.locale is nil at best and — on a reused Puma or
    # job-runner thread — another request's leftover value at worst. That is
    # the #143/#148 bug class. Those templates are handed a locale resolved at
    # enqueue time (Concerns::LocalizedJob) and assigned to @red_locale, so
    # reading it here is what makes the async path independent of thread state.
    #
    # Views rendered in a real dashboard request set no @red_locale and fall
    # through to Current, which is correct there.
    #
    # @return [String] a locale RED ships
    def red_locale
      explicit = defined?(@red_locale) ? @red_locale : nil
      return I18nStore.resolve(explicit) if explicit.present?

      Current.locale_or_default
    rescue StandardError
      I18nStore::DEFAULT_LOCALE
    end

    # Translate for interpolation into a JavaScript string literal.
    #
    # red_t html-escapes, which is right for page text and wrong here. The two
    # sinks in the layout's script blocks disagree about entities: showToast
    # and innerHTML decode &#39; back to an apostrophe, but textContent renders
    # it literally, so a French string would display "d&#39;accéder" on screen.
    #
    # escape_javascript is what the surrounding code already uses for flash
    # messages (`<%= j flash[:notice] %>`), and it is the correct escaping for
    # this position: it neutralizes quotes, backslashes and line terminators
    # that would break out of or truncate the literal, without touching
    # characters the sink will render.
    #
    # Values still pass through the same total lookup, so a missing key is
    # readable text rather than a raise inside a <script> block.
    #
    # @param key [String, Symbol] e.g. "red.ui_js.toast.copied"
    # @return [String] html_safe, escaped for a JS string literal
    def red_js_t(key, **options)
      escape_javascript(I18nStore.translate(key, locale: red_locale, **options)).html_safe
    rescue StandardError
      ""
    end

    # Pluralized variant of red_js_t, for counts written by JS.
    def red_js_tp(key, count:, **options)
      red_js_t(key, count: count, **options)
    end

    # The translation payload handed to the browser as window.RED_I18N.
    #
    # Deliberately NOT the whole dictionary. This ships inside every dashboard
    # page, so it carries only what JavaScript re-renders on the client: the
    # red.js.* subtree and the strftime patterns that formatDateTime() is
    # handed via data-format. Server-rendered strings already arrive as HTML
    # and must never be sent twice.
    #
    # Values are raw, not html-escaped. They are serialized as JSON by
    # js_safe_json — which neutralizes "</" against a </script> breakout — and
    # then consumed as JS strings, so ERB escaping here would render literal
    # &amp;amp; in the browser.
    #
    # @return [Hash] never nil, never raises. {} at worst.
    def red_js_translations
      locale = red_locale

      {
        "locale" => locale,
        "number" => I18nStore.subtree("red.number", locale: locale),
        "js" => I18nStore.subtree("red.js", locale: locale),
        "formats" => I18nStore.subtree("red.time.formats", locale: locale),
        # Not under red.js because the server renders it too — local_time_ago
        # wraps the same key. Sharing one key is the point: both sides then
        # put "ago" wherever the language wants it, rather than each guessing.
        "ago" => I18nStore.translate("red.time.ago", locale: locale)
      }
    rescue StandardError
      {}
    end

    # A strftime pattern for one of ApplicationHelper#local_time's presets,
    # localized. Falls back to the English pattern for an unknown preset.
    #
    # Kept here rather than inline in the view so the Ruby fallback rendering
    # and the browser's data-format re-render always agree on the pattern.
    #
    # @param preset [Symbol, String] :full, :short, :date_only, :time_only, :datetime
    # @return [String] a raw strftime pattern — NOT html-escaped, since it is
    #   consumed by strftime and by the JS date formatter, not rendered as text
    def red_time_format(preset)
      key = "red.time.formats.#{preset}"
      pattern = I18nStore.translate(key, locale: red_locale)

      # A miss returns humanized key text, which would be a nonsense strftime
      # pattern. Detect it by the absence of any % directive and fall back.
      return pattern if pattern.include?("%")

      I18nStore.translate("red.time.formats.full", locale: I18nStore::DEFAULT_LOCALE)
    rescue StandardError
      "%B %d, %Y %I:%M:%S %p"
    end

    # A finished, localized date string for somewhere the browser will not
    # re-render it.
    #
    # Almost every timestamp on the dashboard goes out as a <span data-format>
    # that formatDateTime() localizes client-side. Chart labels cannot: they
    # are serialized into a JS array and handed to Chart.js as plain strings,
    # so whatever the server writes is what the axis shows. Calling strftime
    # directly there is what put English month names on every locale's charts
    # (#178) — Ruby's strftime is not locale-aware.
    #
    # Same formatter the mailers and the Slack/Discord payloads use, so a chart
    # axis and an email agree about what a date looks like.
    #
    # The pattern defaults to the locale's own axis_day rather than being passed
    # in. Every caller used to hardcode "%b %d", which is US ordering: the
    # formatter translates the WORDS but never reorders, so French read
    # "août 06" where it should read "6 août", and ja/zh-CN read "8月 06"
    # instead of "8月6日". Ten of eleven locales were wrong, and the ordering
    # each one needs already lives in red.time.formats.
    #
    # @param time [Time, Date, nil]
    # @param pattern [String, Symbol] a strftime pattern, or one of
    #   red.time.formats' presets — defaults to :axis_day
    # @return [String] "" for nil — an axis label must never read "undefined"
    def red_chart_date(time, pattern = :axis_day)
      return "" if time.nil?

      pattern = red_time_format(pattern) if pattern.is_a?(Symbol)
      time = time.to_time if time.respond_to?(:to_time) && !time.is_a?(Time)
      Services::LocalizedTimeFormatter.call(time, pattern: pattern, locale: red_locale)
    rescue StandardError
      # A chart with an English axis beats a chart that fails to render. If the
      # failure was red_time_format itself, `pattern` is still the Symbol, and
      # strftime(":axis_day") would print that verbatim on the axis — so fall
      # back to a real pattern rather than to the preset's name.
      fallback = pattern.is_a?(Symbol) ? "%b %-d" : pattern.to_s
      time.respond_to?(:strftime) ? time.strftime(fallback) : time.to_s
    end
  end
end
