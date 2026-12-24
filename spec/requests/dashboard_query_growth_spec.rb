# frozen_string_literal: true

require "rails_helper"

# hardening-1-0-rc2/REQ-95: a dashboard page runs a number of SQL statements
# that does not grow with the data. hardening-1-0-rc2/REQ-96: one request to a
# page gives Prosopite nothing to report, so a host that runs it in raise mode
# can open RED's pages.
#
# Each page is requested with the seed at two sizes, inside one example. The
# same statements must run at both, catalog queries included, and the page
# must have shown the larger seed, so a flat count cannot come from an empty
# page or a feature that is switched off.
RSpec.describe "Dashboard query growth", type: :request do
  small = 2
  large = 5

  # Every flag that gates a page or a section of one.
  flags = %i[
    enable_platform_comparison enable_error_correlation enable_breadcrumbs enable_system_health
    detect_swallowed_exceptions enable_rack_attack_tracking enable_missing_translation_tracking
    enable_crash_capture enable_actioncable_tracking enable_activestorage_tracking enable_llm_observability
    enable_diagnostic_dump enable_baseline_alerts enable_occurrence_patterns enable_similar_errors
    enable_co_occurring_errors enable_error_cascades
  ]

  # `shows_seed: false` is for a page that lists no stored rows.
  pages = {
    "Settings" => { path: "/settings", shows_seed: false },
    "Health" => { path: "/health", shows_seed: false },
    "Releases" => { path: "/errors/releases" },
    "Storms" => { path: "/errors/storms" },
    "Diagnostic Dumps" => { path: "/errors/diagnostic_dumps" },
    "Deprecations" => { path: "/errors/deprecations" },
    "N+1 Queries" => { path: "/errors/n_plus_one_summary" },
    "Cache Health" => { path: "/errors/cache_health_summary" },
    "Job Health" => { path: "/errors/job_health_summary" },
    "Database Health" => { path: "/errors/database_health_summary" },
    "Swallowed Exceptions" => { path: "/errors/swallowed_exceptions" },
    "Rack::Attack" => { path: "/errors/rack_attack_summary" },
    "Missing Translations" => { path: "/errors/missing_translations" },
    "Boot Errors" => { path: "/errors/boot_errors" },
    "Action Cable Health" => { path: "/errors/actioncable_health_summary" },
    "Active Storage Health" => { path: "/errors/activestorage_health_summary" },
    "LLM Health" => { path: "/errors/llm_health_summary" },
    "Platform Comparison" => { path: "/errors/platform_comparison" },
    "Correlation" => { path: "/errors/correlation" },
    "Overview" => { path: "/overview" },
    "Overview, as the root" => { path: "/" }
  }

  before do
    config = RailsErrorDashboard.configuration
    config.authenticate_with = -> { true }
    flags.each { |flag| config.public_send("#{flag}=", true) }
  end

  after { RailsErrorDashboard.reset_configuration! }

  # One request to warm what only the first request pays for (column
  # information, autoloading), then the measured one. The cache is cleared
  # before each, so a page that caches its figures computes them both times.
  def measure_page(path)
    url = "/error_dashboard#{path}"
    Rails.cache.clear
    get url
    Rails.cache.clear
    measurement = QueryGrowth.measure { get url }
    [ measurement, response.status, response.body.bytesize ]
  end

  pages.each do |name, page|
    it "#{name} runs the same statements with #{small} and with #{large} of everything" do
      seed = DashboardSeed.new.grow_to(small)
      small_run, small_status, small_bytes = measure_page(page[:path])
      seed.grow_to(large)
      large_run, large_status, large_bytes = measure_page(page[:path])

      expect([ small_status, large_status ]).to eq([ 200, 200 ])
      expect(large_bytes).to be > small_bytes if page.fetch(:shows_seed, true)

      grew = QueryGrowth.difference(small_run, large_run)
      expect(grew).to be_empty,
        "#{page[:path]} ran #{small_run.count} statements at size #{small} and #{large_run.count} at size " \
        "#{large}. Shapes that changed (times at #{small} -> times at #{large}):\n  #{grew.join("\n  ")}"

      reported = QueryGrowth.n_plus_one_report(small_run) | QueryGrowth.n_plus_one_report(large_run)
      expect(reported).to be_empty,
        "Prosopite would report #{reported.size} N+1 on #{page[:path]}:\n  #{reported.join("\n  ")}"
    end
  end

  # The users a page lists are the host's rows, not RED's. A class that
  # answers `where(id:)` stands in for the host's model and records what it
  # was asked, so no table has to be created for it.
  describe "the host's user table" do
    let(:host_users) do
      Class.new do
        class << self
          attr_accessor :lookups

          def where(id:)
            lookups << Array(id)
            []
          end
        end
        self.lookups = []
      end
    end

    before do
      stub_const("QueryGrowthHostUser", host_users)
      RailsErrorDashboard.configuration.user_model = "QueryGrowthHostUser"
      application = create(:application)
      # 22 users with errors of two or more types each.
      22.times do |user|
        (2 + (user % 3)).times { |type| create(:error_log, application: application, user_id: user + 1, error_type: "UserError#{type}") }
      end
    end

    { "/overview" => 5, "/errors/correlation" => 20 }.each do |path, shown|
      it "is asked once by #{path}, for the #{shown} users the page shows" do
        get "/error_dashboard#{path}"

        expect(response).to have_http_status(:ok)
        expect(host_users.lookups.size).to eq(1)
        expect(host_users.lookups.first.size).to eq(shown)
      end
    end
  end

  it "seeds more rows at the larger size in every table it writes" do
    seed = DashboardSeed.new.grow_to(small)
    before = seed.counts
    after = seed.grow_to(large).counts

    expect(before.values).to all(be_positive)
    expect(after.select { |table, rows| rows <= before.fetch(table) }).to eq({})
  end
end
