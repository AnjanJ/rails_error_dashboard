require "rails_error_dashboard/private_backend"

module RailsErrorDashboard
  # RED's own translation store, deliberately isolated from the host app's I18n.
  #
  # WHY A PRIVATE BACKEND INSTEAD OF THE USUAL ENGINE LOAD PATH
  #
  # The conventional way to translate a Rails engine is to append
  # config/locales to I18n.load_path and namespace the keys. That shares the
  # host's backend, and sharing it hands the host three ways to break the
  # dashboard:
  #
  #   1. config.i18n.raise_on_missing_translations = true turns any key we
  #      forgot into a 500 — on the error dashboard, the one page that has to
  #      work when everything else is broken.
  #   2. enforce_available_locales with a short available_locales list raises
  #      I18n::InvalidLocale as soon as RED asks for its own locale.
  #   3. A custom exception_handler can raise on anything it likes.
  #
  # RED's locale is also deliberately independent of the host's — that is the
  # whole point of issue #148. Sharing a backend would re-create the coupling
  # that bug was about.
  #
  # The trade-off: hosts cannot override RED's strings with their own locale
  # files. That is the right default for a self-hosted ops tool, and it can be
  # relaxed later without breaking anything.
  #
  # NOTHING IN HERE MAY RAISE. Every public method is total: it returns a
  # String for any input, including garbage. See #translate.
  module I18nStore
    DEFAULT_LOCALE = "en".freeze

    # The language's own name for itself. See .locale_options for why these are
    # constants rather than translation keys.
    ENDONYMS = {
      "en" => "English",
      "de" => "Deutsch",
      "fr" => "Français",
      "es" => "Español",
      "pt-BR" => "Português (Brasil)",
      "ja" => "日本語",
      "ru" => "Русский",
      "uk" => "Українська",
      "pl" => "Polski",
      "zh-CN" => "简体中文",
      "it" => "Italiano"
    }.freeze

    # Raw backend lookups signal a miss by throwing :exception rather than
    # returning — I18n.translate is what normally catches it. We call the
    # backend directly, so we catch it ourselves.
    MISSING = Object.new.freeze
    private_constant :MISSING

    class << self
      # Translate +key+ in +locale+, falling back to English, then to a
      # readable last resort derived from the key itself.
      #
      # @param key [String, Symbol] dot-separated key, e.g. "red.nav.errors"
      # @param locale [String, Symbol] target locale
      # @return [String] always a String — never nil, never a raise
      def translate(key, locale: DEFAULT_LOCALE, **options)
        return "" if key.nil? || key.to_s.empty?

        resolved = lookup(key, locale, options)
        return resolved unless resolved.equal?(MISSING)

        unless locale.to_s == DEFAULT_LOCALE
          fallback = lookup(key, DEFAULT_LOCALE, options)
          return fallback unless fallback.equal?(MISSING)
        end

        humanized_key(key)
      rescue StandardError
        # Truly last resort. A translation lookup must never be the reason a
        # dashboard page fails to render.
        humanized_key(key)
      end
      alias_method :t, :translate

      # A number as +locale+ writes it: 1234 is "1,234" in English and "1.234"
      # in German, 12.5 is "12.5" and "12,5". Anything else comes back as its
      # own text. RED's format, never the host's: Rails' number helpers read
      # the host's locale through the host's backend, and raise when that does.
      #
      # @param precision [Integer, nil] decimals to write, or as many as it has
      # @return [String] never nil, never raises
      def number(value, locale: DEFAULT_LOCALE, precision: nil)
        return value.to_s unless value.is_a?(Numeric)

        backend.format_number(locale, value, precision: precision)
      rescue StandardError
        value.to_s
      end

      # Fetch a whole branch of the dictionary as a Hash, for callers that need
      # the tree rather than one leaf — the JS payload is the only one today.
      #
      # #translate deliberately treats a Hash result as a miss: a key resolving
      # to a subtree instead of a leaf is a caller bug when you asked for text.
      # Here it is the point, so this is a separate method rather than a flag on
      # #translate.
      #
      # Falls back to English as a whole branch, not key by key. A partially
      # translated locale returning a half-English tree would be harder to
      # debug than one that is cleanly English until it is finished.
      #
      # @param key [String, Symbol] dot-separated key, e.g. "red.js"
      # @return [Hash] deep-frozen dup, or {} for a miss. Never nil, never raises.
      def subtree(key, locale: DEFAULT_LOCALE)
        return {} if key.nil? || key.to_s.empty?

        resolved = lookup_subtree(key, locale)
        return resolved unless resolved.equal?(MISSING)

        unless locale.to_s == DEFAULT_LOCALE
          fallback = lookup_subtree(key, DEFAULT_LOCALE)
          return fallback unless fallback.equal?(MISSING)
        end

        {}
      rescue StandardError
        {}
      end

      # Locales RED ships, derived from the files actually present.
      # @return [Array<Symbol>]
      def available_locales
        @available_locales ||= locale_files.map { |path| File.basename(path, ".yml").to_sym }.sort
      end

      # Each shipped locale paired with its ENDONYM — the language's own name
      # for itself (Deutsch, not German).
      #
      # Deliberately NOT translation keys. An endonym is a property of the
      # language, not of the locale you are viewing from: a picker that renders
      # "German" when viewed from English and "Deutsch" when viewed from German
      # is unusable precisely when you need it, which is when you are stuck in a
      # language you cannot read. Every entry reads the same in every locale.
      #
      # A locale with a file but no entry here falls back to its own tag ("xh"),
      # which is honest and still selectable, rather than being hidden.
      #
      # @return [Array<Array(String, String)>] [locale, endonym] pairs, sorted
      #   by locale so the picker's order is stable.
      def locale_options
        available_locales.map { |locale| [ locale.to_s, ENDONYMS.fetch(locale.to_s, locale.to_s) ] }
      rescue StandardError
        [ [ DEFAULT_LOCALE, ENDONYMS.fetch(DEFAULT_LOCALE) ] ]
      end

      # Resolve an arbitrary value to a locale RED can actually serve.
      # Matches case-insensitively ("EN" -> :en) because a wrong-cased tag that
      # passes a format check but misses the dictionary is a mid-render failure.
      #
      # @return [String] a locale RED ships, or "en"
      def resolve(value)
        candidate = value.to_s.strip
        return DEFAULT_LOCALE if candidate.empty?

        match = available_locales.find { |locale| locale.to_s.casecmp?(candidate) }
        match ? match.to_s : DEFAULT_LOCALE
      rescue StandardError
        DEFAULT_LOCALE
      end

      # @return [Boolean] whether RED ships this locale
      #
      # Compares case-insensitively rather than against a downcased copy —
      # "pt-BR" is a real locale filename and downcasing it would report a
      # locale we ship as unavailable.
      def available?(value)
        candidate = value.to_s.strip
        return false if candidate.empty?

        available_locales.any? { |locale| locale.to_s.casecmp?(candidate) }
      rescue StandardError
        false
      end

      # Double-checked locking. The fast path reads a fully-built backend; the
      # slow path builds it under the mutex. build_backend assigns only after
      # load_translations returns, so no thread can observe a half-loaded
      # backend through @backend.
      def backend
        cached = @backend
        return cached if cached

        load_mutex.synchronize do
          @backend ||= build_backend
        end
      end

      # Test seam. Clears memoized state so specs can reload from disk.
      def reset!
        load_mutex.synchronize do
          @backend = nil
          @available_locales = nil
        end
      end

      private

      # Returns the translated String, or MISSING. Never raises, never throws.
      def lookup(key, locale, options)
        result = catch(:exception) do
          backend.translate(locale.to_s.to_sym, key.to_s, **options)
        end

        # A miss throws :exception carrying an I18n::MissingTranslation.
        return MISSING if result.is_a?(::I18n::MissingTranslation)
        return MISSING if result.nil?

        # A key that resolves to a subtree rather than a leaf is a caller bug,
        # not something to render.
        return MISSING if result.is_a?(Hash)

        result.to_s
      rescue ::I18n::InvalidPluralizationData
        # A locale supplying only :other while :count is 1 (or missing a plural
        # category the count needs). Real risk for translated locales — English
        # has one/other, but not every language's forms line up. Fall through so
        # the caller gets English rather than a 500.
        MISSING
      rescue StandardError
        MISSING
      end

      # Returns a Hash for a subtree key, or MISSING. Never raises, never throws.
      def lookup_subtree(key, locale)
        result = catch(:exception) do
          backend.translate(locale.to_s.to_sym, key.to_s)
        end

        return MISSING unless result.is_a?(Hash)

        result
      rescue StandardError
        MISSING
      end

      # The backend is a PrivateBackend, not a bare Backend::Simple: two
      # upstream load-time behaviours let the host app decide what RED's
      # dictionary CONTAINS, and both are fixed there as invariants rather than
      # worked around here. See private_backend.rb for the mechanism — the
      # short version is that a host allowlist could strip RED's own locales
      # out of RED's own dictionary, and the first lookup could merge the
      # host's entire load_path in. Neither raises; both just render English.
      #
      # Found in P4-T3 by a spec fixture that kept resolving to English.
      def build_backend
        PrivateBackend.new.tap do |backend|
          # Load each file individually rather than in one call, and never let
          # one bad file take the dictionary down with it.
          #
          # load_translations raises for anything it cannot read: a file
          # deleted between Dir.glob and the open (locale_files is memoized, so
          # the gap is real), a YAML syntax error, a permissions problem. A
          # single call loses every locale to the first failure, and the raise
          # escapes into whatever was rendering — which for RED is the error
          # dashboard, the one page that must not break. NOTHING IN THIS FILE
          # MAY RAISE (see the class comment); this was the last unguarded call.
          #
          # A file that fails is skipped and logged. The remaining locales load,
          # and any key the skipped file would have supplied falls back to
          # English through the normal path.
          locale_files.each do |file|
            backend.load_translations(file)
          rescue StandardError => e
            warn_unloadable_locale(file, e)
          end
        end
      end

      # A locale file that cannot be read is a real problem, but not one worth
      # breaking the dashboard over. Logged rather than raised, and guarded
      # because the logger itself must not be the thing that raises.
      def warn_unloadable_locale(file, error)
        ::Rails.logger&.warn(
          "[RailsErrorDashboard] Skipped unreadable locale file #{file}: #{error.class} - #{error.message}"
        )
      rescue StandardError
        nil
      end

      def locale_files
        # base: takes the path as it is; in the pattern, a [ or { in it would
        # be read as one (hardening-1-0-rc2/REQ-148).
        dir = locales_path
        Dir.glob("*.yml", base: dir).sort.map { |name| File.join(dir, name) }
      end

      def locales_path
        File.expand_path("../../config/locales", __dir__)
      end

      # "red.nav.error_logs" -> "Error logs". Readable, and never the string
      # "translation missing", which must never reach a user's screen.
      def humanized_key(key)
        segment = key.to_s.split(".").last.to_s
        return "" if segment.empty?

        segment.tr("_", " ").capitalize
      end

      def load_mutex
        @load_mutex ||= Mutex.new
      end
    end
  end
end
