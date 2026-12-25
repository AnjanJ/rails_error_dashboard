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

  # `shows_seed: false` is for a page that lists no stored rows. A path that
  # needs a row's id is a lambda, called with the seed. `prepare` runs in the
  # example before the page is requested.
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
    "Overview, as the root" => { path: "/" },
    "Analytics" => { path: "/errors/analytics" },
    "User Impact" => { path: "/errors/user_impact" },
    "Error list" => { path: "/errors" },
    "Error list, searched" => { path: "/errors?search=seed" },
    "Error list, one application" => { path: ->(seed) { "/errors?application_id=#{seed.applications.first.id}" } },
    "Error page" => { path: ->(seed) { "/errors/#{seed.first_error.id}" } },
    "Error page, one occurrence" => {
      path: ->(seed) { "/errors/#{seed.first_error.id}?occurrence=#{seed.first_occurrence.id}" }
    },
    # What an open error list renews its live-update tokens with: JSON, no rows.
    "Live-update tokens" => {
      path: "/errors/live_streams", shows_seed: false,
      prepare: -> { allow(RailsErrorDashboard::Services::ErrorBroadcaster).to receive(:available?).and_return(true) }
    }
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
      instance_exec(&page[:prepare]) if page[:prepare]
      seed = DashboardSeed.new.grow_to(small)
      path = page[:path].respond_to?(:call) ? page[:path].call(seed) : page[:path]
      small_run, small_status, small_bytes = measure_page(path)
      seed.grow_to(large)
      large_run, large_status, large_bytes = measure_page(path)

      expect([ small_status, large_status ]).to eq([ 200, 200 ])
      expect(large_bytes).to be > small_bytes if page.fetch(:shows_seed, true)

      grew = QueryGrowth.difference(small_run, large_run)
      expect(grew).to be_empty,
        "#{path} ran #{small_run.count} statements at size #{small} and #{large_run.count} at size " \
        "#{large}. Shapes that changed (times at #{small} -> times at #{large}):\n  #{grew.join("\n  ")}"

      reported = QueryGrowth.n_plus_one_report(small_run) | QueryGrowth.n_plus_one_report(large_run)
      expect(reported).to be_empty,
        "Prosopite would report #{reported.size} N+1 on #{path}:\n  #{reported.join("\n  ")}"
    end
  end

  # hardening-1-0-rc2/REQ-97: every GET route the engine draws is requested
  # above, so a new page cannot ship without these checks. A route is matched
  # to a page by the controller and action its path leads to.
  describe "the routes it covers" do
    # [controller, action] of the GET routes that none of the given pages requests.
    def unrequested_routes(pages)
      routes = RailsErrorDashboard::Engine.routes
      row = Struct.new(:id).new(1)
      seed = Struct.new(:applications, :first_error, :first_occurrence).new([ row ], row, row)
      requested = pages.values.map do |page|
        path = page[:path].respond_to?(:call) ? page[:path].call(seed) : page[:path]
        routes.recognize_path(path.split("?").first, method: :get).values_at(:controller, :action)
      end
      drawn = routes.routes.select { |route| route.verb == "GET" }.map { |route| route.defaults.values_at(:controller, :action) }

      drawn.uniq - requested
    end

    it "are every GET route the engine draws" do
      expect(RailsErrorDashboard::Engine.routes.routes.count { |route| route.verb == "GET" }).to be >= 26
      expect(unrequested_routes(pages)).to eq([]),
        "These GET routes are not in the `pages` list of #{__FILE__}, so nothing checks that their " \
        "statements stay flat: #{unrequested_routes(pages).map { |route| route.join('#') }.join(', ')}"
    end

    it "would name a route that no page requests" do
      without_storms = pages.reject { |_name, page| page[:path] == "/errors/storms" }
      without_the_error_page = pages.reject { |name, _page| name.start_with?("Error page") }

      expect(unrequested_routes(without_storms)).to eq([ %w[rails_error_dashboard/errors storms] ])
      expect(unrequested_routes(without_the_error_page)).to eq([ %w[rails_error_dashboard/errors show] ])
    end
  end

  # hardening-1-0-rc2/REQ-96: a page loads no association row by row and
  # preloads none it doesn't read. Bullet reports both in a host; here each is
  # pinned by what the page asks one table.
  describe "what the error page and the lists load" do
    def statements_on(table, path)
      url = "/error_dashboard#{path}"
      get url
      QueryGrowth.measure { get url }.statements.grep(/rails_error_dashboard_#{table}\b/)
    end

    # The discussion card lists the comments in one of two places: beside the
    # linked issue's comments when the error has a linked issue, on their own
    # when it has none.
    { "no linked issue" => nil, "a linked issue" => "https://github.com/example/app/issues/7" }.each do |issue, url|
      [ 2, 5 ].each do |size|
        it "reads the error's comments in one statement, newest first, with #{size} of them and #{issue}" do
          seed = DashboardSeed.new.grow_to(size)
          seed.first_error.update_columns(external_issue_url: url, external_issue_provider: url && "github")

          expect(statements_on("error_comments", "/errors/#{seed.first_error.id}").size).to eq(1)
          # The seed writes "comment 0" first and "comment <size - 1>" last.
          expect(response.body.scan(/comment (\d+)/).flatten.map(&:to_i).uniq).to eq((0...size).to_a.reverse)
        end
      end
    end

    it "reads cascade patterns for the cascades it shows, and preloads none" do
      seed = DashboardSeed.new.grow_to(3)

      statements = statements_on("cascade_patterns", "/errors/#{seed.first_error.id}")

      # One for the errors this one follows, one for the errors that follow it.
      expect(statements.size).to eq(2)
      expect(statements).to all(match(/cascade_probability/))
    end

    it "hands the error page its related errors already loaded" do
      seed = DashboardSeed.new.grow_to(3)

      get "/error_dashboard/errors/#{seed.first_error.id}"

      related = controller.view_assigns.fetch("related_errors")
      expect(related).to be_an(Array)
      expect(related.size).to eq(2)
    end

    it "hands the error list its page of errors already loaded, each with its application" do
      # Three applications and no filter, so the Application column is shown.
      DashboardSeed.new.grow_to(3)

      get "/error_dashboard/errors"

      errors = controller.view_assigns.fetch("errors")
      expect(errors).to be_loaded
      expect(errors.size).to be > 3
      expect(errors).to all(satisfy("have its application loaded") { |error| error.association(:application).loaded? })
      # No "is there any row?" question before the rows themselves. The one
      # probe left is the layout's, for the retention banner.
      probes = statements_on("error_logs", "/errors").grep(/\ASELECT 1 AS one/i).grep_v(/last_seen_at/)
      expect(probes).to eq([])
    end

    # A preload nothing reads is what Bullet calls unused eager loading. The
    # list has an Application column only when there is more than one
    # application and it isn't filtered to one of them.
    it "preloads the rows' applications for the Application column, and not when the list has none" do
      seed = DashboardSeed.new.grow_to(2)
      preloads = lambda do |path|
        get "/error_dashboard#{path}"
        [ controller.view_assigns.fetch("errors").includes_values, response.body.include?(">App</th>") ]
      end

      expect(preloads.call("/errors")).to eq([ [ :application ], true ])
      expect(preloads.call("/errors?search=seed")).to eq([ [ :application ], true ])
      expect(preloads.call("/errors?application_id=#{seed.applications.first.id}")).to eq([ [], false ])
      # And no row reads its application there: the rows follow the same rule as the column.
      expect(statements_on("applications", "/errors?application_id=#{seed.applications.first.id}").grep(/WHERE/)).to eq([])
    end

    it "preloads no application for a dashboard with one application" do
      application = create(:application)
      3.times { |index| create(:error_log, application: application, error_type: "OnlyApp#{index}") }

      get "/error_dashboard/errors"

      expect(controller.view_assigns.fetch("errors").includes_values).to eq([])
      expect(statements_on("applications", "/errors").grep(/WHERE/)).to eq([])
      expect(response.body).not_to include(">App</th>")
    end

    it "hands the overview its critical alerts already loaded" do
      DashboardSeed.new.grow_to(3)

      get "/error_dashboard/overview"

      alerts = controller.view_assigns.fetch("critical_alerts")
      expect(alerts).to be_an(Array)
      expect(alerts).not_to be_empty
    end
  end

  # The users a page lists are the host's rows, not RED's: HostUserDouble
  # stands in for the host's model and records what it was asked.
  describe "the host's user table" do
    let(:host_users) { HostUserDouble.build }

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
