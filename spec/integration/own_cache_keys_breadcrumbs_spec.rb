# frozen_string_literal: true

require "rails_helper"
require "tmpdir"

# hardening-1-0-rc2/REQ-121. A trail is what the host did before the error. RED
# uses Rails.cache while a trail is open: a capture with live updates on asks it
# which columns the error list shows, so the next error of the same request used
# to have RED's own cache reads in its trail.
# RED's own code runs with the trail set aside (BreadcrumbCollector.without_trail),
# whatever its keys are called.
RSpec.describe "RED's own cache keys in a capture's breadcrumbs", type: :request do
  let(:config) { RailsErrorDashboard.configuration }
  let(:collector) { RailsErrorDashboard::Services::BreadcrumbCollector }
  let(:subscriber) { RailsErrorDashboard::Subscribers::BreadcrumbSubscriber }

  around do |example|
    Dir.mktmpdir { |dir| (@cache_dir = dir) && example.run }
  end

  before do
    RailsErrorDashboard.reset_configuration!
    config.enable_breadcrumbs = true
    config.breadcrumb_buffer_size = 1_000
    config.async_logging = false
    config.enable_storm_protection = false
    config.sampling_rate = 1.0
    config.application_name = "Own Cache Keys"
    config.authenticate_with = -> { true }
    subscriber.subscribe!
    collector.init_buffer
  end

  after do
    subscriber.unsubscribe!
    collector.clear_buffer
    RailsErrorDashboard.reset_configuration!
  end

  # The keys the block read or wrote in the cache, as the store reports them.
  def keys_used(&block)
    keys = []
    listen = ->(*, payload) { keys << payload[:key].to_s }
    ActiveSupport::Notifications.subscribed(listen, /\Acache_(read|write)\.active_support\z/, &block)
    keys
  end

  # A store reports a key as it stores it: with the namespace in front, and the
  # file store as the path of the entry's file.
  stores = {
    "memory" => ->(_dir) { ActiveSupport::Cache::MemoryStore.new },
    "namespaced memory" => ->(_dir) { ActiveSupport::Cache::MemoryStore.new(namespace: "shop:v2") },
    "file" => ->(dir) { ActiveSupport::Cache::FileStore.new(dir) },
    "namespaced file" => ->(dir) { ActiveSupport::Cache::FileStore.new(dir, namespace: "shop") },
    "null" => ->(_dir) { ActiveSupport::Cache::NullStore.new }
  }

  stores.each do |name, build|
    it "are left out of a sync capture, and the host's kept, in a #{name} store" do
      allow(Rails).to receive(:cache).and_return(build.call(@cache_dir))
      allow(RailsErrorDashboard::Services::ErrorBroadcaster).to receive(:available?).and_return(true)
      stub_const("Turbo::StreamsChannel", Class.new) unless defined?(Turbo::StreamsChannel)
      %i[broadcast_prepend_to broadcast_replace_to].each { |name| allow(Turbo::StreamsChannel).to receive(name) }

      own = []
      2.times do |index|
        Rails.cache.read("users/#{index}")
        Rails.cache.write("carts/#{index}", 1)
        own.concat(keys_used { RailsErrorDashboard::Commands::LogError.call(StandardError.new("own keys #{%w[a b][index]}")) })
      end

      # Of each capture: the first one's would be in the second one's trail.
      expect(own.map { |key| CGI.unescape(key) }.grep(%r{red/columns/}).size).to be >= 2
      expect(own.grep(/application_id/)).to eq([]) # the application is looked up in the database (REQ-112)
      trails = RailsErrorDashboard::ErrorLog.where("message LIKE 'own keys%'").order(:id).map { |error| JSON.parse(error.breadcrumbs) }
      expect(trails.map { |trail| trail.select { |crumb| crumb["c"] == "cache" }.map { |crumb| crumb["m"][/\A\w+ \w+/] } })
        .to eq([ [ "cache read", "cache write" ] ] * 2)
      expect(trails.flatten.map { |crumb| crumb["m"] }.join("\n")).to match(/users.*carts/m)
    end
  end

  # What the host's own keys may look like without being RED's.
  %w[
    users/1 error_dashboard_settings red/flags red/columns_of/users dashboard_stats/42 analytics_stats/daily
    filter_options/products/12 rate_limit:10.0.0.1:/login:29000000 views/orders/index:abc/orders/1
    source_code/main/app.rb/3 reports/red/cache_gen my_error_dashboard/application_id/Shop
  ].each do |key|
    it "do not include the host's #{key}" do
      [ nil, "shop" ].each do |namespace|
        ActiveSupport::Cache::MemoryStore.new(namespace: namespace).read(key)
        ActiveSupport::Cache::FileStore.new(@cache_dir, namespace: namespace).read(key)
      end

      expect(collector.harvest.count { |crumb| crumb[:c] == "cache" }).to eq(4)
    end
  end

  it "do not include a host's key that is not valid UTF-8" do
    ActiveSupport::Cache::MemoryStore.new.read("users/\xFF")

    expect(collector.harvest.map { |crumb| crumb[:c] }).to eq(%w[cache])
  end

  # The same names are a host's when the host uses them: who runs decides, not
  # what the key says.
  %w[error_dashboard/application_id/Shop red/cache_gen views/rails_error_dashboard/errors:abc].each do |key|
    it "include #{key} when the host itself reads it" do
      ActiveSupport::Cache::MemoryStore.new.read(key)

      expect(collector.harvest.map { |crumb| crumb[:m] }).to eq([ "cache read: #{key}" ])
    end
  end

  # Every key RED uses, read out of the code that builds it, run where RED runs
  # it: on a page, in a job, in the rate limiter. A new use of the cache fails
  # the list below until it is added here.
  describe "every key RED uses" do
    let(:error) do
      create(:error_log, breadcrumbs: nil, backtrace: "#{Rails.root}/config/routes.rb:1:in 'block'",
        external_issue_provider: "github", external_issue_number: 42, external_issue_repo: "me/shop",
        external_issue_url: "https://github.com/me/shop/issues/42")
    end
    let(:own_keys) do
      controller = RailsErrorDashboard::ErrorsController.new
      pages = Object.new.extend(RailsErrorDashboard::BacktraceHelper)
      config.enable_source_code_integration = true
      config.enable_git_blame = true
      limiter = RailsErrorDashboard::Middleware::RateLimiter.new(->(_env) { [ 200, {}, [] ] })
      config.enable_rate_limiting = true
      work = lambda do
        RailsErrorDashboard::Services::AnalyticsCacheManager.clear
        RailsErrorDashboard::Services::ErrorBroadcaster.column_visibility(nil)
        RailsErrorDashboard::Services::ErrorBroadcaster.column_visibility(7)
        [ nil, 7 ].each do |id|
          RailsErrorDashboard::Queries::DashboardStats.call(application_id: id)
          RailsErrorDashboard::Queries::AnalyticsStats.call(30, application_id: id)
          RailsErrorDashboard::Queries::FilterOptions.call(application_id: id)
        end
        %w[issue_state issue_comments].each { |kind| Rails.cache.read(controller.send(:issue_cache_key, kind, error)) }
        frame = { file_path: "app/models/order.rb", line_number: 3 }
        pages.read_source_code(frame)
        pages.read_git_blame(frame)
      end
      raised = nil
      stub_const("OwnCacheKeysJob", Class.new(RailsErrorDashboard::ApplicationJob) do
        define_method(:perform) do
          work.call
        rescue StandardError => e
          raised = e
        end
      end)
      keys_used do
        OwnCacheKeysJob.perform_now
        raise raised if raised

        limiter.call(Rack::MockRequest.env_for("#{config.engine_mount_path}/errors", "REMOTE_ADDR" => "10.0.0.1"))
        limiter.call(Rack::MockRequest.env_for("#{config.engine_mount_path}/errors", "REMOTE_ADDR" => "2001:db8::1"))
      end
    end
    # What the pages add: the retention banner and the view fragments.
    let(:page_keys) do
      config.retention_days = 30
      caching = ActionController::Base.perform_caching
      store = ActionController::Base.cache_store
      ActionController::Base.perform_caching = true
      ActionController::Base.cache_store = Rails.cache
      begin
        keys_used do
          [ "", "/errors", "/errors/#{error.id}", "/errors/analytics" ].each do |path|
            get "/error_dashboard#{path}"
            expect(response).to have_http_status(:ok), path
          end
        end
      ensure
        ActionController::Base.perform_caching = caching
        ActionController::Base.cache_store = store
      end
    end

    [ nil, "shop" ].each do |namespace|
      %w[MemoryStore FileStore].each do |store|
        it "is left out in a #{store}#{" with a namespace" if namespace}" do
          cache = ActiveSupport::Cache.const_get(store).new(*(@cache_dir if store == "FileStore"), namespace: namespace)
          allow(Rails).to receive(:cache).and_return(cache)
          # Each request opens a trail of its own and drops it at its end, so
          # what is left to harvest here says nothing about the pages.
          crumbs = []
          allow(collector).to receive(:add).and_wrap_original do |original, category, message, **rest|
            crumbs << [ category, message ]
            original.call(category, message, **rest)
          end

          used = (own_keys + page_keys).map { |key| CGI.unescape(key) }

          %w[
            red/cache_gen red/columns/ red/retention_overdue/ red/issue_state/ red/issue_comments/ dashboard_stats/
            analytics_stats/ filter_options/ rate_limit: source_code/ git_blame/ views/rails_error_dashboard/
          ].each { |own| expect(used).to include(a_string_including(own)) }
          expect(crumbs.map(&:first)).to include("controller") # the pages did have a trail
          expect(crumbs.select { |category, _| category == "cache" }).to eq([])
        end
      end
    end

    it "is built by code this spec covers" do
      root = RailsErrorDashboard::Engine.root
      uses = Dir[root.join("{lib,app}/**/*.{rb,erb}")].select { |path| File.read(path).match?(/^(?!\s*#).*(Rails\.cache|DashboardCache\.|<% cache(_if)?\b)/) }

      expect(uses.map { |path| Pathname(path).relative_path_from(root).to_s }).to match_array(%w[
        app/controllers/rails_error_dashboard/application_controller.rb
        app/controllers/rails_error_dashboard/errors_controller.rb
        app/helpers/rails_error_dashboard/application_helper.rb
        app/helpers/rails_error_dashboard/backtrace_helper.rb
        app/views/rails_error_dashboard/errors/_error_info.html.erb
        app/views/rails_error_dashboard/errors/_request_context.html.erb
        app/views/rails_error_dashboard/errors/_similar_errors.html.erb
        lib/rails_error_dashboard/middleware/rate_limiter.rb
        lib/rails_error_dashboard/queries/analytics_stats.rb
        lib/rails_error_dashboard/queries/dashboard_stats.rb
        lib/rails_error_dashboard/queries/filter_options.rb
        lib/rails_error_dashboard/services/analytics_cache_manager.rb
        lib/rails_error_dashboard/services/dashboard_cache.rb
        lib/rails_error_dashboard/services/error_broadcaster.rb
      ])
    end
  end
end
