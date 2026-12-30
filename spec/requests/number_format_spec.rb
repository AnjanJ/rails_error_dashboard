# frozen_string_literal: true

require "rails_helper"

# hardening-1-0-rc2/REQ-142. 147 counts in the views had no separator, 72 more
# were passed into a string without one, and those that had one took the host's.
#
# Each page is rendered from a small seed whose every count is made 1,234 on
# its way to the view, and every number with decimals 1,234.5, so one a page
# forgets shows as a bare 1234, or with a point where the language has a comma.
RSpec.describe "The dashboard's number format", type: :request do
  written = { "en" => "1,234", "de" => "1.234", "fr" => "1\u202F234" }

  flags = %i[
    enable_platform_comparison enable_error_correlation enable_breadcrumbs enable_system_health
    detect_swallowed_exceptions enable_rack_attack_tracking enable_missing_translation_tracking
    enable_crash_capture enable_actioncable_tracking enable_activestorage_tracking enable_llm_observability
    enable_diagnostic_dump enable_baseline_alerts enable_occurrence_patterns enable_similar_errors
    enable_co_occurring_errors enable_error_cascades
  ]

  pages = {
    "Overview" => "/overview", "Error list" => "/errors", "Analytics" => "/errors/analytics",
    "Platform Comparison" => "/errors/platform_comparison", "Correlation" => "/errors/correlation",
    "Releases" => "/errors/releases", "User Impact" => "/errors/user_impact", "Storms" => "/errors/storms",
    "Diagnostic Dumps" => "/errors/diagnostic_dumps", "Deprecations" => "/errors/deprecations",
    "N+1 Queries" => "/errors/n_plus_one_summary", "Cache Health" => "/errors/cache_health_summary",
    "Job Health" => "/errors/job_health_summary", "Database Health" => "/errors/database_health_summary",
    "Swallowed Exceptions" => "/errors/swallowed_exceptions", "Rack::Attack" => "/errors/rack_attack_summary",
    "Missing Translations" => "/errors/missing_translations", "Boot Errors" => "/errors/boot_errors",
    "Action Cable Health" => "/errors/actioncable_health_summary",
    "Active Storage Health" => "/errors/activestorage_health_summary", "LLM Health" => "/errors/llm_health_summary",
    "Error page" => ->(seed) { "/errors/#{seed.first_error.id}" }
  }

  # Integers that aren't counts: ids, a percentage, and the pages' own settings.
  not_counts = /(\A|_)ids?\z|rate\z|percentage|utilization|\A(days|applications|current_application_id)\z/

  let(:config) { RailsErrorDashboard.configuration }

  before do
    config.authenticate_with = -> { true }
    flags.each { |flag| config.public_send("#{flag}=", true) }
  end

  after { RailsErrorDashboard.reset_configuration! }

  define_method(:enlarge) do |value, name|
    case value
    when Hash then value.to_h { |key, inner| [ key, enlarge(inner, key.is_a?(Symbol) ? key.to_s : name) ] }
    when Array then value.map { |inner| enlarge(inner, name) }
    when Integer then name.match?(not_counts) ? value : 1_234
    when Float then 1_234.5
    else value
    end
  end

  def enlarge_every_count
    allow_any_instance_of(RailsErrorDashboard::ErrorsController)
      .to receive(:view_assigns).and_wrap_original do |original|
        original.call.to_h { |name, value| [ name, name.start_with?("_") ? value : enlarge(value, name) ] }
      end
  end

  # What a reader sees: the text, and the tooltips.
  def visible
    page = Nokogiri::HTML(response.body)
    page.css("script, style").remove
    [ page.text, *page.css("[title]").map { |node| node["title"] } ].join("\n")
  end

  def bare(text)
    text.scan(/^.*(?<![\d.])1234(?!\d).*$/).map(&:strip)
  end

  # Numbers with a decimal point. In German a point before three digits
  # separates thousands, and versions have points of their own.
  def with_a_point(text)
    text.gsub(/\b(Ruby|Rails|v)\s*\d[\d.]*/, "").lines.map(&:strip)
      .grep(/(?<![\w.])\d+\.(?:\d{1,2}|\d{4,})(?![\d.])/)
  end

  pages.each do |name, page|
    it "is used for every count on #{name} (hardening-1-0-rc2/REQ-142)" do
      seed = DashboardSeed.new.grow_to(2)
      counts = { "size" => 1_234, "busy" => 1_234, "idle" => 1_234, "dead" => 1_234, "waiting" => 1_234 }
      queue = { "adapter" => "sidekiq", "enqueued" => 1_234, "failed" => 1_234, "dead" => 1_234, "retry" => 1_234,
                "workers" => 1_234 }
      health = {
        "process_memory" => { "rss_mb" => 1_234.5, "swap_mb" => 1_234.5, "rss_peak_mb" => 1_234.5, "os_threads" => 1_234 }, "thread_count" => 1_234,
        "file_descriptors" => { "open" => 1_234, "limit" => 1_234, "utilization_pct" => 10.5 },
        "system_load" => { "load_1m" => 1.5, "load_5m" => 1.5, "load_15m" => 1.5, "load_ratio" => 1.5, "cpu_count" => 4 },
        "system_memory" => { "available_mb" => 1_234, "total_mb" => 1_234, "used_pct" => 10.5, "swap_used_mb" => 1_234 },
        "tcp_connections" => { "established" => 1_234, "close_wait" => 1_234, "time_wait" => 1_234 },
        "gc" => { "heap_live_slots" => 1_234, "major_gc_count" => 1_234 },
        "puma" => { "running" => 1_234, "max_threads" => 1_234, "pool_capacity" => 1_234, "backlog" => 1_234 },
        "ruby_vm" => { "constant_cache_invalidations" => 1_234, "constant_cache_misses" => 1_234,
                       "shape_cache_size" => 1_234 },
        "yjit" => { "compiled_iseq_count" => 1_234, "compiled_block_count" => 1_234, "invalidation_count" => 1_234,
                    "code_region_size" => 1_536, "compile_time_ns" => 1_500_000 },
        "connection_pool" => counts, "job_queue" => queue
      }
      crumbs = JSON.parse(seed.first_error.breadcrumbs)
      crumbs.last["meta"].merge!("input_tokens" => "1234", "output_tokens" => "1234")
      RailsErrorDashboard::ErrorLog.update_all(occurrence_count: 1_234)
      RailsErrorDashboard::ErrorLog.where(id: seed.first_error.id)
        .update_all(system_health: health.to_json, breadcrumbs: crumbs.to_json, user_agent: "curl/8")
      RailsErrorDashboard::CascadePattern.update_all(frequency: 1_234, parent_occurrences: 1_234, cascade_probability: 1.0)
      RailsErrorDashboard::StormEvent.update_all(events_counted_only: 1_234, events_overflow: 1_234, peak_rate_per_minute: 1_234,
        top_fingerprints: [ { "class" => "A", "message" => "b", "count" => 1_234 } ].to_json)
      RailsErrorDashboard::DiagnosticDump.update_all(
        dump_data: { pid: 7, uptime_seconds: 1_234 * 60, system_health: health }.to_json
      )
      enlarge_every_count

      written.each do |locale, number|
        config.dashboard_locale = locale
        Rails.cache.clear
        get "/error_dashboard#{page.respond_to?(:call) ? page.call(seed) : page}"

        expect(response).to have_http_status(:ok)
        expect(visible).to include(number), "#{name} shows no #{number} in #{locale}"
        # The dump's own JSON is shown as it was stored.
        shown = bare(visible).reject { |line| line.match?(/\A"\w+": 1234(\.5)?,?\z/) }
        expect(shown).to be_empty, "#{name} in #{locale} shows a bare count:\n#{shown.join("\n")}"
        next if locale == "en"

        pointed = with_a_point(visible).reject { |line| line.match?(/\A"\w+": [\d.]+,?\z/) }
        expect(pointed).to be_empty, "#{name} in #{locale} shows a decimal point:\n#{pointed.join("\n")}"
        # A comma ends a CSS value or an aria-value.
        expect(response.body).not_to match(/(?:width: |aria-value\w+=")\d[^"%;]*,\d/)
      end
    end
  end

  describe "whatever the host's number format is" do
    def in_a_host(backend, locale: :de)
      original = I18n.backend
      I18n.backend = backend
      I18n.with_locale(locale) { yield }
    ensure
      I18n.backend = original
    end

    it "keeps RED's separator, and the host keeps its own (hardening-1-0-rc2/REQ-142)" do
      create(:error_log, occurrence_count: 1_234)
      host = I18n::Backend::Chain.new(I18n::Backend::Simple.new, I18n.backend)
      host.store_translations(:de, number: { format: { delimiter: "'" } })

      in_a_host(host) do
        written.each do |locale, number|
          config.dashboard_locale = locale
          get "/error_dashboard/errors"
          expect(visible).to include(number)
          expect(visible).not_to include("1'234")
        end
        expect(ActiveSupport::NumberHelper.number_to_delimited(1_234)).to eq("1'234")
        expect(I18n.locale).to eq(:de)
      end
    end

    it "asks the host's backend for no number format (hardening-1-0-rc2/REQ-142)" do
      create(:error_log, occurrence_count: 1_234)
      asked = []
      allow(I18n.backend).to receive(:translate).and_wrap_original do |original, locale, key, *rest, **options|
        asked << key.to_s if key.to_s.start_with?("number")
        original.call(locale, key, *rest, **options)
      end

      get "/error_dashboard/errors"

      expect(response).to have_http_status(:ok)
      expect(asked).to be_empty
    end
  end

  it "writes how long a storm lasted in the dashboard's language (hardening-1-0-rc2/REQ-142)" do
    RailsErrorDashboard::StormEvent.create!(started_at: 3_800.seconds.ago, ended_at: Time.current, peak_rate_per_minute: 1)
    config.dashboard_locale = "de"

    get "/error_dashboard/errors/storms"

    expect(visible).to include("1 Stunde, 3 Minuten, 20 Sekunden")
  end

  it "leaves an id as it is (hardening-1-0-rc2/REQ-142)" do
    error = create(:error_log, id: 123_456)

    get "/error_dashboard/errors/#{error.id}"

    expect(Nokogiri::HTML(response.body).title).to include("#123456")
    expect(response.body).not_to include("123,456")
  end

  # Pagy's own "Displaying items 1201-1225 of 1234 in total", on 15 pages.
  describe "in Pagy's line about the page" do
    def misses(total)
      now = Time.current
      rows = (1..total).map do |number|
        { locale: "en", translation_key: "key.#{number}", key_digest: Digest::SHA256.hexdigest("en key.#{number}"),
          miss_count: 1, first_seen_at: now, last_seen_at: now, created_at: now, updated_at: now }
      end
      columns = RailsErrorDashboard::MissingTranslation.column_names
      rows.each_slice(500) do |slice|
        RailsErrorDashboard::MissingTranslation.insert_all!(slice.map { |row| row.select { |key, _| columns.include?(key.to_s) } })
      end
    end

    def line(locale, **params)
      config.dashboard_locale = locale
      get "/error_dashboard/errors/missing_translations", params: params
      Nokogiri::HTML(response.body).at_css("span.pagy.info").text
    end

    it "separates the range and the total (hardening-1-0-rc2/REQ-142)" do
      misses(1_234)

      expect(line("en", page: 49)).to eq("Displaying items 1,201-1,225 of 1,234 in total")
      expect(line("de", page: 49)).to eq("Zeige Einträge 1.201-1.225 von 1.234 gesamt")
      expect(line("fr", page: 49)).to eq("Affichage des éléments 1\u202F201 à 1\u202F225 sur 1\u202F234 au total")
      # 1,234 takes Russian's "few" form, which only the number itself can choose.
      expect(line("ru", page: 49)).to eq("Всего 1\u00A0234 записи, показаны с 1\u00A0201 по 1\u00A0225")
    end

    it "is Pagy's own below 1,000 (hardening-1-0-rc2/REQ-142)" do
      misses(30)

      expect(line("en")).to eq("Displaying items 1-25 of 30 in total")
    end
  end

  describe "after a form" do
    around do |example|
      forgery = ActionController::Base.allow_forgery_protection
      ActionController::Base.allow_forgery_protection = false
      example.run
    ensure
      ActionController::Base.allow_forgery_protection = forgery
    end

    let(:error) { create(:error_log) }

    it "follows the language chosen in the session (hardening-1-0-rc2/REQ-142)" do
      create(:error_log, occurrence_count: 1_234)
      config.dashboard_locale = "en"
      post "/error_dashboard/locale", params: { locale: "de" }

      get "/error_dashboard/errors"

      expect(visible).to include("1.234")
      expect(visible).not_to include("1,234")
    end

    written.each do |locale, number|
      it "separates the count of a batch in #{locale} (hardening-1-0-rc2/REQ-142)" do
        config.dashboard_locale = locale
        allow(RailsErrorDashboard::Commands::BatchResolveErrors).to receive(:call)
          .and_return(success: true, count: 1_234, errors: [])

        post "/error_dashboard/errors/batch_action", params: { action_type: "resolve", error_ids: [ error.id ] }

        expect(flash[:notice]).to include(number)
      end

      it "separates a text limit in #{locale} (hardening-1-0-rc2/REQ-142)" do
        config.dashboard_locale = locale
        limit = number.sub("1", "9").sub("234", "979")

        post "/error_dashboard/errors/#{error.id}/mute", params: { reason: "a" * 9_980 }

        expect(flash[:alert]).to include(limit)
      end
    end
  end
end
